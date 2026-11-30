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

    It 'decodes a BOM-less UTF-16 LE file' {
        $bytes = [System.Text.Encoding]::Unicode.GetBytes("plain ascii text here`n" + (Get-Text 0x2713) + "`n")
        $r = Invoke-Checker (New-FixtureRepo @{ 'nobom.txt' = $bytes })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'nobom\.txt:2:1 U\+2713 ' -Because $r.Text
    }

    It 'decodes a BOM-less UTF-16 BE file' {
        $bytes = [System.Text.Encoding]::BigEndianUnicode.GetBytes("plain ascii text here`n" + (Get-Text 0x00A0) + "`n")
        $r = Invoke-Checker (New-FixtureRepo @{ 'nobombe.txt' = $bytes })
        $r.Text | Should -Match 'nobombe\.txt:2:1 U\+00A0 ' -Because $r.Text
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

Describe 'Test-TrackedCharacters decoding without a byte order mark' {
    # The encoding is not inferred from where the NUL bytes fall: every plausible decoding is
    # scanned. These files defeat a parity heuristic.
    It 'finds an emoji in a BOM-less UTF-16 LE file whose only NUL is at an even offset' {
        # U+1F600 as UTF-16 LE is 3D D8 00 DE: one NUL, at index 2.
        $r = Invoke-Checker (New-FixtureRepo @{ 'le.txt' = [byte[]]@(0x3D, 0xD8, 0x00, 0xDE) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'le\.txt:1:1 U\+1F600 ' -Because $r.Text
    }

    It 'finds an em dash in a BOM-less UTF-16 BE file that holds no NUL' {
        # U+2014 as UTF-16 BE is 20 14: no NUL, and valid UTF-8 only as a space plus a control.
        $r = Invoke-Checker (New-FixtureRepo @{ 'be.txt' = [byte[]]@(0x20, 0x14) })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'be\.txt:1:1 U\+2014 ' -Because $r.Text
    }

    It 'does not invent hits from a BOM-less UTF-16 LE file that holds an ampersand' {
        # Read as big endian, the '&' unit is U+2600, an emoji; the ASCII-count tie-break drops it.
        $bytes = [System.Text.Encoding]::Unicode.GetBytes("a & b`n")
        $r = Invoke-Checker (New-FixtureRepo @{ 'amp.txt' = $bytes })
        $r.Code | Should -Be 0 -Because $r.Text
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
        $small = & $time 4000
        $large = & $time 32000
        ($large / [Math]::Max($small, 0.001)) | Should -BeLessThan 12 -Because "small=$small s, large=$large s"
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
