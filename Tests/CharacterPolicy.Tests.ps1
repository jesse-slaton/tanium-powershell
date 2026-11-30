#Requires -Version 5.1
# Tests for Tools/Test-TrackedCharacters.ps1 (issue #64), the check that rejects emoji and
# search-hostile characters in tracked files. Each test builds a throwaway git repository under
# $TestDrive, writes fixture files as raw bytes (this file stays ASCII, so every offending
# character is built from a code point), stages them, and runs the checker in a child process.
# The last test runs the checker on this repository itself.

BeforeAll {
    $script:SourceRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).ProviderPath
    $script:Checker = Join-Path $script:SourceRoot 'Tools/Test-TrackedCharacters.ps1'
    $script:HostPath = (Get-Process -Id $PID).Path
    if (-not (Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'git must be on PATH: the checker lists files with git ls-files.'
    }
    $script:RepoCounter = 0

    function script:Get-Text {
        # Text from code points, so this file never holds the characters themselves.
        param ([int[]]$CodePoint)
        -join ($CodePoint | ForEach-Object { [char]::ConvertFromUtf32($_) })
    }

    function script:ConvertTo-Utf8 {
        param ([string]$Text, [bool]$Bom = $false)
        $body = (New-Object System.Text.UTF8Encoding -ArgumentList $false).GetBytes($Text)
        if ($Bom) { [byte[]]@(0xEF, 0xBB, 0xBF) + $body } else { $body }
    }

    function script:Invoke-Checker {
        # Runs the checker in a child host with a local Continue preference (Windows PowerShell
        # 5.1 turns native stderr into errors under Stop) and returns exit code and text.
        param ([string]$Repo)
        $saved = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $out = & $script:HostPath -NoProfile -File $script:Checker -Root $Repo 2>&1
            $code = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = $saved }
        [pscustomobject]@{
            Code = $code
            Text = ((($out | ForEach-Object { "$_" }) -join "`n") -replace "`e\[[0-9;]*[A-Za-z]", '')
        }
    }

    function script:New-FixtureRepo {
        # Files: hashtable of relative path -> bytes. Allow: the .emoji-allow.toml text, or $null.
        param ([hashtable]$Files, [string]$Allow = $null)
        $script:RepoCounter++
        $repo = Join-Path $TestDrive "fixture$($script:RepoCounter)"
        [void](New-Item -ItemType Directory -Path $repo)
        & git -C $repo init -q
        if ($Allow) {
            [System.IO.File]::WriteAllBytes((Join-Path $repo '.emoji-allow.toml'), (ConvertTo-Utf8 $Allow))
        }
        foreach ($name in $Files.Keys) {
            $path = Join-Path $repo $name
            [void](New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force)
            [System.IO.File]::WriteAllBytes($path, [byte[]]$Files[$name])
        }
        & git -C $repo add -A
        $repo
    }
}

Describe 'Test-TrackedCharacters rejects' {
    # Every case is one .ps1 fixture holding the offending text, the expected U+ code and the
    # position the report must give.
    It 'rejects <Name>' -ForEach @(
        @{ Name = 'an emoji'; Cp = @(0x1F600); Code = 'U+1F600'; Line = 1; Col = 7 }
        @{ Name = 'an emoji with the FE0F variation selector'; Cp = @(0x2764, 0xFE0F); Code = 'U+FE0F'; Line = 1; Col = 8 }
        @{ Name = 'a ZWJ emoji sequence'; Cp = @(0x1F468, 0x200D, 0x1F469); Code = 'U+200D'; Line = 1; Col = 8 }
        @{ Name = 'a literal U+2713 check mark'; Cp = @(0x2713); Code = 'U+2713'; Line = 1; Col = 7 }
        @{ Name = 'a zero-width space'; Cp = @(0x200B); Code = 'U+200B'; Line = 1; Col = 7 }
        @{ Name = 'a no-break space'; Cp = @(0x00A0); Code = 'U+00A0'; Line = 1; Col = 7 }
        @{ Name = 'a bidi control'; Cp = @(0x202E); Code = 'U+202E'; Line = 1; Col = 7 }
        @{ Name = 'a typographic double quote'; Cp = @(0x201C); Code = 'U+201C'; Line = 1; Col = 7 }
        @{ Name = 'a typographic apostrophe'; Cp = @(0x2019); Code = 'U+2019'; Line = 1; Col = 7 }
        @{ Name = 'an em dash'; Cp = @(0x2014); Code = 'U+2014'; Line = 1; Col = 7 }
        @{ Name = 'an en dash'; Cp = @(0x2013); Code = 'U+2013'; Line = 1; Col = 7 }
        @{ Name = 'a skin-tone modifier'; Cp = @(0x1F3FD); Code = 'U+1F3FD'; Line = 1; Col = 7 }
        @{ Name = 'a regional-indicator flag'; Cp = @(0x1F1FA, 0x1F1F8); Code = 'U+1F1FA'; Line = 1; Col = 7 }
        @{ Name = 'an emoji tag character'; Cp = @(0xE0067); Code = 'U+E0067'; Line = 1; Col = 7 }
        @{ Name = 'a word joiner'; Cp = @(0x2060); Code = 'U+2060'; Line = 1; Col = 7 }
        @{ Name = 'an isolate bidi control'; Cp = @(0x2067); Code = 'U+2067'; Line = 1; Col = 7 }
    ) {
        $repo = New-FixtureRepo @{ 'bad.ps1' = (ConvertTo-Utf8 ('$a = "' + (Get-Text $Cp) + '"' + "`n")) }
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match ([regex]::Escape("bad.ps1:$($Line):$($Col) $Code ")) -Because $r.Text
        $r.Text | Should -Match 'fix \(' -Because 'a fix hint follows the hits'
    }

    It 'rejects a byte order mark that is not at the start of the file' {
        $repo = New-FixtureRepo @{ 'mid.txt' = (ConvertTo-Utf8 ('one' + (Get-Text 0xFEFF) + "two`n")) }
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'mid\.txt:1:4 U\+FEFF ' -Because $r.Text
    }

    It 'reports the column in code points after an earlier surrogate pair' {
        $repo = New-FixtureRepo @{ 'col.txt' = (ConvertTo-Utf8 ((Get-Text 0x1F600) + (Get-Text 0x00A0) + "`n")) }
        $r = Invoke-Checker $repo
        $r.Text | Should -Match 'col\.txt:1:2 U\+00A0 ' -Because $r.Text
    }

    It 'decodes a UTF-16 LE file with a BOM instead of skipping it' {
        $bytes = [byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes("ok`n" + (Get-Text 0x1F600) + "`n")
        $r = Invoke-Checker (New-FixtureRepo @{ 'u16.txt' = $bytes })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'u16\.txt:2:1 U\+1F600 ' -Because $r.Text
    }

    It 'decodes a UTF-16 BE file with a BOM' {
        $bytes = [byte[]]@(0xFE, 0xFF) + [System.Text.Encoding]::BigEndianUnicode.GetBytes("ok`n" + (Get-Text 0x200B) + "`n")
        $r = Invoke-Checker (New-FixtureRepo @{ 'u16be.txt' = $bytes })
        $r.Text | Should -Match 'u16be\.txt:2:1 U\+200B ' -Because $r.Text
    }

    It 'rejects typographic characters in a fenced code block of a Markdown file' {
        $text = "Prose with " + (Get-Text 0x2014) + " is fine.`n``````powershell`n`$a = " + (Get-Text 0x201C) + "`n```````n"
        $r = Invoke-Checker (New-FixtureRepo @{ 'doc.md' = (ConvertTo-Utf8 $text) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'doc\.md:3:6 U\+201C ' -Because $r.Text
        $r.Text | Should -Not -Match 'doc\.md:1:' -Because 'prose outside the fence is allowed'
    }

    It 'rejects an emoji in Markdown prose too' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'doc.md' = (ConvertTo-Utf8 ("Done " + (Get-Text 0x2705) + "`n")) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'doc\.md:1:6 U\+2705 ' -Because $r.Text
    }
}

Describe 'Test-TrackedCharacters encoding policy' {
    # No byte order mark means strict UTF-8; valid UTF-8 with a control character is an unresolved
    # encoding (probably BOM-less UTF-16): never scanned, always exit 2.
    It 'exits 2 and names the file for <Name>' -ForEach @(
        @{ Name = 'BOM-less UTF-16 BE U+2600 (26 00, which LE reads as an ampersand)'; Bytes = [byte[]]@(0x26, 0x00) }
        @{ Name = 'BOM-less UTF-16 BE U+2014 (20 14)'; Bytes = [byte[]]@(0x20, 0x14) }
        @{ Name = 'BOM-less UTF-16 LE ASCII text'; Bytes = [System.Text.Encoding]::Unicode.GetBytes("a & b`n") }
    ) {
        $r = Invoke-Checker (New-FixtureRepo @{ 'enc.txt' = $Bytes })
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'enc\.txt' -Because $r.Text
        $r.Text | Should -Match 'byte order mark' -Because $r.Text
    }

    It 'reports 3D D8 00 DE FD FF 00 01 as unresolved: a literal U+FFFD is not a bad decode' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'fffd.txt' = [byte[]]@(0x3D, 0xD8, 0x00, 0xDE, 0xFD, 0xFF, 0x00, 0x01) })
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'fffd\.txt' -Because $r.Text
    }

    It 'skips D8 D8 as binary: it decodes to replacement characters in both byte orders' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'surrogate.bin' = [byte[]]@(0xD8, 0xD8) })
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'skipped .*surrogate\.bin' -Because $r.Text
    }

    It 'reports a UTF-16 byte order mark with an odd byte count as unresolved' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'odd.txt' = [byte[]]@(0xFF, 0xFE, 0x61, 0x00, 0x62) })
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'odd\.txt' -Because $r.Text
        $r.Text | Should -Match 'odd number of bytes' -Because $r.Text
    }

    It 'reports a UTF-16 byte order mark with a malformed surrogate as unresolved' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'bad.txt' = [byte[]]@(0xFF, 0xFE, 0x3C, 0xD8, 0x41, 0x00) })
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'bad\.txt' -Because $r.Text
    }

    It 'reports 3D D8 00 DE 00 01 as unresolved when only one byte order is plausible' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'half.txt' = [byte[]]@(0x3D, 0xD8, 0x00, 0xDE, 0x00, 0x01) })
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'half\.txt' -Because $r.Text
    }

    It 'reports BOM-less UTF-16 LE U+1F600 (3D D8 00 DE) as an unresolved encoding' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'enc.txt' = [byte[]]@(0x3D, 0xD8, 0x00, 0xDE) })
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'enc\.txt' -Because $r.Text
        $r.Text | Should -Match 'UTF-16' -Because $r.Text
    }

    It 'reports every hit and every unresolved file, then exits 2' {
        $repo = New-FixtureRepo @{
            'hit.ps1' = (ConvertTo-Utf8 ('$a = "' + (Get-Text 0x1F600) + "`"`n"))
            'u16.txt' = [byte[]]@(0x26, 0x00)
        }
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'hit\.ps1:1:7 U\+1F600 ' -Because $r.Text
        $r.Text | Should -Match 'u16\.txt' -Because $r.Text
    }

    It 'scans a UTF-16 LE file with a BOM that holds an emoji and exits 1' {
        $bytes = [byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes((Get-Text 0x1F600) + "`n")
        $r = Invoke-Checker (New-FixtureRepo @{ 'bom16.txt' = $bytes })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'bom16\.txt:1:2 U\+1F600 ' -Because $r.Text
    }

    It 'scans a UTF-8 file with a BOM and a form feed instead of skipping it' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'ff.txt' = (ConvertTo-Utf8 "page one`f`npage two`n" $true) })
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'still finds a hit in a file with a form feed' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'ff.txt' = (ConvertTo-Utf8 ("one`f`n" + (Get-Text 0x00A0) + "`n") $true) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'ff\.txt:2:1 U\+00A0 ' -Because $r.Text
    }
}

Describe 'Test-TrackedCharacters tracked names and a leading BOM' {
    It 'rejects typographic characters in a fence that is the first line after a BOM' {
        $fence = '`' * 3
        $text = $fence + "`n" + (Get-Text 0x2014) + "`n" + $fence + "`n"
        $r = Invoke-Checker (New-FixtureRepo @{ 'doc.md' = (ConvertTo-Utf8 $text $true) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'doc\.md:2:1 U\+2014 ' -Because $r.Text
    }

    It 'does not let a tracked name starting with :: inject a workflow command' {
        $repo = Join-Path $TestDrive 'colon-repo'
        [void](New-Item -ItemType Directory -Path $repo)
        & git -C $repo init -q
        $name = '::error::pwned.txt'
        try { [System.IO.File]::WriteAllBytes([System.IO.Path]::Combine($repo, $name), (ConvertTo-Utf8 ('x' + (Get-Text 0x00A0) + "`n"))) }
        catch { Set-ItResult -Skipped -Because "the filesystem rejects a file name with a colon: $($_.Exception.Message)"; return }
        & git -C $repo add -A
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 1 -Because $r.Text
        ($r.Text -split "`n" | Where-Object { $_ -match '^::' }).Count | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'U\+003AU\+003Aerror' -Because $r.Text
    }

    It 'scans a tracked file whose name contains a newline' {
        $repo = Join-Path $TestDrive 'newline-repo'
        [void](New-Item -ItemType Directory -Path $repo)
        & git -C $repo init -q
        $name = "bad`nname.txt"
        try { [System.IO.File]::WriteAllBytes((Join-Path $repo $name), (ConvertTo-Utf8 ('x' + (Get-Text 0x00A0) + "`n"))) }
        catch { Set-ItResult -Skipped -Because "the filesystem rejects a file name with a newline: $($_.Exception.Message)"; return }
        & git -C $repo add -A
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'U\+00A0' -Because $r.Text
        # The name is attacker-controlled, so the newline must be escaped rather than printed
        # raw, or a crafted name could forge a line in the CI log.
        $r.Text | Should -Match 'badU\+000Aname\.txt' -Because $r.Text
        ($r.Text -split "`n" | Where-Object { $_ -match '^name\.txt:' }).Count | Should -Be 0 -Because $r.Text
    }
}

Describe 'Test-TrackedCharacters Markdown fences' {
    # The dash is allowed in prose and rejected inside a fence; the hit's line says which side of
    # the fence the checker thought it was on. Fences are built from variables so this file holds
    # no literal fence line.
    BeforeAll {
        $script:B3 = '`' * 3
        $script:B4 = '`' * 4
        $script:T3 = '~' * 3
        $script:T4 = '~' * 4
        $script:T5 = '~' * 5
        $script:Dash = Get-Text 0x2014
    }

    It 'keeps <Name>' -ForEach @(
        @{ Name = 'a backtick fence open across a tilde line'; Parts = @('B3', 'T3', 'D', 'B3'); Line = 3 }
        @{ Name = 'a four-backtick fence open across a three-backtick line'; Parts = @('B4', 'B3', 'D', 'B4'); Line = 3 }
        @{ Name = 'a fence open across a closing-looking line with trailing text'; Parts = @('B3', 'B3 text', 'D', 'B3'); Line = 3 }
    ) {
        $map = @{ B3 = $script:B3; B4 = $script:B4; T3 = $script:T3; D = $script:Dash; 'B3 text' = ($script:B3 + ' text') }
        $text = (($Parts | ForEach-Object { $map[$_] }) -join "`n") + "`n"
        $r = Invoke-Checker (New-FixtureRepo @{ 'doc.md' = (ConvertTo-Utf8 $text) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match "doc\.md:$($Line):1 U\+2014 " -Because $r.Text
    }

    It 'allows prose after a fence that is properly closed' {
        $lines = @($script:B3, $script:T3, 'code', $script:B3, $script:Dash, $script:T4, 'x', $script:T5, $script:Dash)
        $r = Invoke-Checker (New-FixtureRepo @{ 'doc.md' = (ConvertTo-Utf8 (($lines -join "`n") + "`n")) })
        $r.Code | Should -Be 0 -Because $r.Text
    }
}

Describe 'Test-TrackedCharacters scaling' {
    It 'reports the column of the last of many hits on one line' {
        $line = ((Get-Text 0x00A0) * 10000) + "`n"
        $r = Invoke-Checker (New-FixtureRepo @{ 'wide.txt' = (ConvertTo-Utf8 $line) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'wide\.txt:1:10000 U\+00A0 ' -Because $r.Text
    }

    It 'scans a line in linear time: eight times the hits cost well under quadratic time' {
        # Wall-clock absolute limits are machine-dependent, so compare two sizes. A rescan of the
        # line per hit makes the ratio 20 or more at these sizes; one forward pass keeps it near 8.
        . $script:Checker
        $nbsp = Get-Text 0x00A0
        $time = {
            param ([int]$Hits)
            $text = ($nbsp * $Hits) + "`n"
            # Best of three: a single timed run on a loaded machine can double, which would make
            # this test flake without any change in the code under test.
            $best = [double]::MaxValue
            for ($attempt = 0; $attempt -lt 3; $attempt++) {
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $found = @(Find-DisallowedCharacter -Text $text -Path 'wide.txt' -IsMarkdown $false)
                $sw.Stop()
                if ($found.Count -ne $Hits) { throw "expected $Hits hits, got $($found.Count)" }
                if ($sw.Elapsed.TotalSeconds -lt $best) { $best = $sw.Elapsed.TotalSeconds }
            }
            $best
        }
        [void](& $time 500)
        $smallHits = 4000
        $largeHits = 64000
        # Compare the cost per hit, not the total: a linear scan costs the same per hit at any
        # size, a rescan per hit grows with the size. Normalising removes the constant factor a
        # loaded runner adds, which is what made a raw ratio flake.
        $smallRate = (& $time $smallHits) / $smallHits
        $largeRate = (& $time $largeHits) / $largeHits
        ($largeRate / [Math]::Max($smallRate, 1e-9)) | Should -BeLessThan 8 -Because "small=$smallRate s/hit, large=$largeRate s/hit"
    }
}

Describe 'Test-TrackedCharacters allowlist validation' {
    It 'exits 2 and names the entry for <Name>' -ForEach @(
        @{ Name = 'a backslash escape'; Entry = '\**' }
        @{ Name = 'an empty string'; Entry = '' }
        @{ Name = 'an absolute path'; Entry = '/etc/**' }
        @{ Name = 'a drive path'; Entry = 'C:/vendor/**' }
        @{ Name = 'a parent segment'; Entry = '../vendor/**' }
        @{ Name = 'a brace pattern'; Entry = 'vendor/{a,b}.txt' }
    ) {
        $repo = New-FixtureRepo @{ 'a.txt' = (ConvertTo-Utf8 "ok`n") } -Allow ('exclude = [ "good/**", "' + $Entry + '" ]')
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'exclude entry #2' -Because $r.Text
    }
}

Describe 'Test-TrackedCharacters exclusion case' {
    It 'does not exempt a path that differs from the glob only in case' {
        $bad = ConvertTo-Utf8 ('$a = "' + (Get-Text 0x1F600) + "`"`n")
        $repo = New-FixtureRepo @{ 'tests/fixtures/emoji.ps1' = $bad } -Allow 'exclude = [ "Tests/Fixtures/**" ]'
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'tests/fixtures/emoji\.ps1:1:7 ' -Because $r.Text
    }
}

Describe 'Test-TrackedCharacters accepts' {
    It 'accepts plain ASCII, with LF or CRLF line endings' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'a.ps1' = (ConvertTo-Utf8 "Write-Output 'hi'`r`nexit 0`r`n"); 'b.txt' = (ConvertTo-Utf8 "ok`n") })
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'accepts a UTF-8 byte order mark at the start of a file' {
        $r = Invoke-Checker (New-FixtureRepo @{ 'bom.ps1' = (ConvertTo-Utf8 "Write-Output 1`n" $true) })
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'accepts typographic quotes and dashes in Markdown prose' {
        $text = 'It' + (Get-Text 0x2019) + 's a ' + (Get-Text 0x201C) + 'quote' + (Get-Text 0x201D) + ' ' + (Get-Text 0x2013) + ' and ' + (Get-Text 0x2014) + "`n"
        $r = Invoke-Checker (New-FixtureRepo @{ 'notes.md' = (ConvertTo-Utf8 $text) })
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'skips a binary file' {
        $bytes = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x00, 0xF0, 0x9F, 0x98, 0x80, 0x00, 0x01)
        $r = Invoke-Checker (New-FixtureRepo @{ 'image.png' = $bytes })
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'skipped .*image\.png'
    }

    It 'passes a fixture under an excluded path' {
        $bad = ConvertTo-Utf8 ('$a = "' + (Get-Text 0x1F600) + (Get-Text 0x00A0) + (Get-Text 0x201C) + "`"`n")
        $repo = New-FixtureRepo @{ 'Tests/Fixtures/emoji.ps1' = $bad; 'vendor/lib/x.txt' = $bad } -Allow @'
# fixtures and vendored code only
exclude = [
  "Tests/Fixtures/**",   # test fixtures
  "vendor/**/*.txt",
]
'@
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'still rejects a file outside the excluded paths' {
        $bad = ConvertTo-Utf8 ('$a = "' + (Get-Text 0x1F600) + "`"`n")
        $repo = New-FixtureRepo @{ 'Tests/Fixtures/emoji.ps1' = $bad; 'Tests/Other/emoji.ps1' = $bad } -Allow 'exclude = [ "Tests/Fixtures/**" ]'
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'Tests/Other/emoji\.ps1:1:7 '
        $r.Text | Should -Not -Match 'Tests/Fixtures'
    }

    It 'fails closed on a malformed .emoji-allow.toml' {
        $repo = New-FixtureRepo @{ 'a.txt' = (ConvertTo-Utf8 "ok`n") } -Allow 'allow = [ "x" ]'
        $r = Invoke-Checker $repo
        $r.Code | Should -Be 2 -Because $r.Text
    }
}

Describe 'Test-TrackedCharacters on this repository' {
    It 'finds no disallowed character in any tracked file' {
        $r = Invoke-Checker $script:SourceRoot
        $r.Code | Should -Be 0 -Because $r.Text
    }
}
