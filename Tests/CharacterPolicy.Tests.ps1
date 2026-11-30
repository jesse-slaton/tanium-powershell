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
