#Requires -Version 5.1
# Tests for Tools/Test-TrackedIdentifiers.ps1 (issue #26), the allowlist-shaped scan for hosts,
# email domains, UNC paths, workstation paths and IPv4 addresses. Each test builds a throwaway
# git repository under $TestDrive, writes fixtures, stages them and runs the scan in a child
# process. Fixtures use reserved names only (example.net, *.invalid, RFC 5737 ranges): the
# allowlist in each fixture repo is narrowed to example.net, so a reserved name that the real
# allowlist accepts is still a finding there. Strings that would trip the scan on this very file
# (a non-system drive path, a home path) are assembled from pieces.

BeforeAll {
    $script:SourceRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).ProviderPath
    $script:Scanner = Join-Path $script:SourceRoot 'Tools/Test-TrackedIdentifiers.ps1'
    $script:HostPath = (Get-Process -Id $PID).Path
    if (-not (Get-Command -Name git -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'git must be on PATH: the scan lists files with git ls-files.'
    }
    $script:RepoCounter = 0
    $script:Narrow = "hosts = [ `"example.net`" ]`nips = [ `"192.0.2.0/24`" ]`n"

    function script:ConvertTo-Utf8 {
        param ([string]$Text)
        (New-Object System.Text.UTF8Encoding -ArgumentList $false).GetBytes($Text)
    }

    function script:Invoke-Scan {
        # Child host, local Continue preference (Windows PowerShell 5.1 turns native stderr into
        # errors under Stop), the private-list variable set or cleared explicitly.
        param ([string]$Repo, [string]$PrivateList = '')
        $saved = $ErrorActionPreference
        $savedEnv = $env:TANIUM_PRIVATE_IDENTIFIERS_FILE
        $ErrorActionPreference = 'Continue'
        try {
            if ($PrivateList) { $env:TANIUM_PRIVATE_IDENTIFIERS_FILE = $PrivateList }
            else { Remove-Item Env:\TANIUM_PRIVATE_IDENTIFIERS_FILE -ErrorAction SilentlyContinue }
            $out = & $script:HostPath -NoProfile -File $script:Scanner -Root $Repo 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $saved
            if ($null -ne $savedEnv) { $env:TANIUM_PRIVATE_IDENTIFIERS_FILE = $savedEnv }
            else { Remove-Item Env:\TANIUM_PRIVATE_IDENTIFIERS_FILE -ErrorAction SilentlyContinue }
        }
        [pscustomobject]@{
            Code = $code
            Text = ((($out | ForEach-Object { "$_" }) -join "`n") -replace "`e\[[0-9;]*[A-Za-z]", '')
        }
    }

    function script:New-FixtureRepo {
        param ([hashtable]$Files, [string]$Allow = $script:Narrow)
        $script:RepoCounter++
        $repo = Join-Path $TestDrive "idfix$($script:RepoCounter)"
        [void](New-Item -ItemType Directory -Path $repo)
        & git -C $repo init -q
        if ($Allow) {
            [System.IO.File]::WriteAllBytes((Join-Path $repo '.identifier-allow.toml'), (ConvertTo-Utf8 $Allow))
        }
        foreach ($name in $Files.Keys) {
            $path = Join-Path $repo $name
            [void](New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force)
            $value = $Files[$name]
            # A byte array that went through a function return arrives as object[]; both are bytes.
            $bytes = if ($value -is [array]) { [byte[]]$value } else { ConvertTo-Utf8 ([string]$value) }
            [System.IO.File]::WriteAllBytes($path, $bytes)
        }
        & git -C $repo add -A
        $repo
    }
}

Describe 'Test-TrackedIdentifiers rejects' {
    # One fixture per category. Value is the text the scan must NOT print back.
    It 'rejects <Name> and reports only category and position' -ForEach @(
        @{ Name = 'a URL host outside the allowlist'; Text = 'x = "https://corp.example.invalid/path"'; Cat = 'url-host'; Col = 14; Value = 'corp.example.invalid' }
        @{ Name = 'an scp-style remote host'; Text = ('git@' + 'corp.example.invalid:team/repo.git'); Cat = 'url-host'; Col = 5; Value = 'corp.example.invalid' }
        @{ Name = 'an email domain outside the reserved set'; Text = 'mail = someone@corp.example.invalid'; Cat = 'email-domain'; Col = 8 + 8; Value = 'corp.example.invalid' }
        @{ Name = 'a UNC path with a literal host'; Text = ('x = ' + '\\corp.example.invalid\share'); Cat = 'unc-path'; Col = 7; Value = 'corp.example.invalid' }
        @{ Name = 'a path on a non-system drive'; Text = ('$p = "Q:' + '\fixture-dir\sub"'); Cat = 'drive-path'; Col = 7; Value = 'fixture-dir' }
        @{ Name = 'a profile path with a literal account'; Text = ('$p = "C:' + '\Users\fixtureuser\x"'); Cat = 'drive-path'; Col = 7; Value = 'fixtureuser' }
        @{ Name = 'a Unix home path'; Text = ('p = ' + '/ho' + 'me/fixtureuser/x'); Cat = 'home-path'; Col = 5; Value = 'fixtureuser' }
        @{ Name = 'an address outside the allowlist'; Text = 'ip = 198.51.100.7'; Cat = 'ipv4'; Col = 6; Value = '198.51.100.7' }
    ) {
        $repo = New-FixtureRepo @{ 'bad.ps1' = ($Text + "`n") }
        $r = Invoke-Scan $repo
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match ([regex]::Escape("bad.ps1:1:$($Col) $Cat")) -Because $r.Text
        $r.Text | Should -Not -Match ([regex]::Escape($Value)) -Because 'the matched text is never printed'
        $r.Text | Should -Match 'fix \(' -Because 'a fix hint follows the hits'
    }

    It 'decodes a UTF-16 file with a byte order mark instead of skipping it' {
        $bytes = [byte[]]@(0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes("ok`nx = https://corp.example.invalid/`n")
        $r = Invoke-Scan (New-FixtureRepo @{ 'u16.txt' = $bytes })
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'u16\.txt:2:13 url-host'
    }

    It 'reports a finding at the right line in a file with a byte order mark' {
        $bytes = [byte[]]@(0xEF, 0xBB, 0xBF) + (ConvertTo-Utf8 "ok`nx = https://corp.example.invalid/`n")
        $r = Invoke-Scan (New-FixtureRepo @{ 'bom.ps1' = $bytes })
        $r.Text | Should -Match 'bom\.ps1:2:13 url-host' -Because $r.Text
    }
}

Describe 'Test-TrackedIdentifiers accepts' {
    It 'accepts every class of public or reserved value' {
        $allow = "hosts = [ `"example.net`", `"*.invalid`", `"github.com`" ]`nips = [ `"192.0.2.0/24`", `"8.8.8.8`" ]`n"
        $text = @(
            'a = "https://git.example.net/team/repo.git"'
            'b = "https://github.com/some/repo"'
            'c = "http://x.invalid/"'
            'd = "https://$Tenant.example.net/api"'
            'e = someone@example.net'
            'f = ' + '\\' + '$Server\root'
            'g = "C:\Program Files\App"'
            'h = "C:\Windows\Temp"'
            'i = "C:\ProgramData\Thing"'
            'j = "C:\Users\*\AppData"'
            'k = "C:\Users\$env:USERNAME\x"'
            'l = "$env:ProgramData\Thing"'
            'm = "HKLM:\SOFTWARE\Vendor"'
            'n = 192.0.2.77'
            'o = 8.8.8.8'
            'p = 127.0.0.1'
            'q = "ModuleVersion = 1.2.3.4"'
            'r = "https://' + '$' + 'Host/x"'
        ) -join "`n"
        $r = Invoke-Scan (New-FixtureRepo @{ 'ok.ps1' = $text } -Allow $allow)
        $r.Code | Should -Be 0 -Because $r.Text
        $r.Text | Should -Match 'skipped: no private list'
    }

    It 'skips a plain-glob path when the allowlist says so, and only that path' {
        $allow = $script:Narrow + "paths = [ `"Tests/Fixtures/**`" ]`n"
        $line = 'x = "https://corp.example.invalid/"' + "`n"
        $repo = New-FixtureRepo @{ 'Tests/Fixtures/a.txt' = $line; 'Tests/Other/b.txt' = $line } -Allow $allow
        $r = Invoke-Scan $repo
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'Tests/Other/b\.txt:1:' -Because $r.Text
        $r.Text | Should -Not -Match 'Tests/Fixtures'
    }
}

Describe 'Test-TrackedIdentifiers version suppression' {
    It 'reports an address on a line that also mentions a version' {
        $r = Invoke-Scan (New-FixtureRepo @{ 'a.txt' = "server = 192.0.2.1; version = 1`n" } -Allow 'ips = [ "198.51.100.0/24" ]')
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'a\.txt:1:10 ipv4'
    }

    It 'does not report a four-part version assigned to a version variable' {
        # A pinned version is usually written this way in PowerShell.
        $r = Invoke-Scan (New-FixtureRepo @{ 'a.txt' = "`$ModuleVersion = '2.1.0.2'`n" } -Allow 'ips = [ "198.51.100.0/24" ]')
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'does not report a dotted number directly after a version keyword' {
        $r = Invoke-Scan (New-FixtureRepo @{ 'a.txt' = "version = 1.2.3.4`nVersion: 5.6.7.8`n" } -Allow 'ips = [ "198.51.100.0/24" ]')
        $r.Code | Should -Be 0 -Because $r.Text
    }
}

Describe 'Test-TrackedIdentifiers allowlist policy' {
    # The allowlist holds classes of public things. A literal organization value must not fit.
    It 'exits 2 on <Name>' -ForEach @(
        @{ Name = 'a literal host that is neither reserved nor a known public vendor'; Toml = 'hosts = [ "corp.example.invalid" ]' }
        @{ Name = 'a literal subdomain of a reserved domain'; Toml = 'hosts = [ "internal.example.com" ]' }
        @{ Name = 'a literal single-label host'; Toml = 'hosts = [ "fileserver01" ]' }
        @{ Name = 'a literal address'; Toml = 'ips = [ "198.51.100.7" ]' }
        @{ Name = 'a private-range address block'; Toml = ('ips = [ "10.0' + '.0.0/8" ]') }
        @{ Name = 'a paths entry with an unknown category prefix'; Toml = 'paths = [ "anything:Tests/**" ]' }
        @{ Name = 'a paths entry with a url-host category prefix'; Toml = 'paths = [ "url-host:Tests/**" ]' }
        @{ Name = 'a paths entry with an ipv4 category prefix'; Toml = 'paths = [ "ipv4:**" ]' }
        @{ Name = 'a paths entry with a private-list category prefix'; Toml = 'paths = [ "private-list:**" ]' }
        @{ Name = 'a paths entry that is the whole repository'; Toml = 'paths = [ "**" ]' }
        @{ Name = 'a paths entry that is a single wildcard'; Toml = 'paths = [ "*" ]' }
        @{ Name = 'a paths entry that starts root-wide'; Toml = 'paths = [ "**/Tests/**" ]' }
        @{ Name = 'a paths entry with no literal component'; Toml = 'paths = [ "*/**" ]' }
        @{ Name = 'a paths entry with an absolute glob'; Toml = 'paths = [ "/etc/**" ]' }
        @{ Name = 'a private-list key'; Toml = 'private-list = [ "**" ]' }
        @{ Name = 'an unknown key'; Toml = 'values = [ "x" ]' }
        @{ Name = 'a key given twice'; Toml = "hosts = [ `"example.net`" ]`nhosts = [ `"example.org`" ]" }
        @{ Name = 'something that is not an array of strings'; Toml = 'hosts = "example.net"' }
    ) {
        $r = Invoke-Scan (New-FixtureRepo @{ 'a.txt' = "ok`n" } -Allow $Toml)
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Not -Match 'fileserver01' -Because 'the rejected value is not echoed'
    }

    It 'names the entry number when a category-prefixed path is rejected' {
        $r = Invoke-Scan (New-FixtureRepo @{ 'a.txt' = "ok`n" } -Allow ($script:Narrow + 'paths = [ "a.txt", "url-host:Tests/**" ]'))
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'paths entry #2 ' -Because $r.Text
    }

    It 'rejects <Name> as a paths entry, naming the entry and what is allowed' -ForEach @(
        @{ Name = 'a whole top-level directory glob'; Glob = 'Packages/**' }
        @{ Name = 'a top-level directory wildcard glob'; Glob = 'Packages/*' }
        @{ Name = 'a glob outside the fixture and vendor areas'; Glob = 'Tests/Unit/**' }
        @{ Name = 'a glob under an area the tree does not have'; Glob = 'vendor/**' }
        @{ Name = 'a recursive wildcard glob inside a directory'; Glob = 'Packages/**/*.ps1' }
        @{ Name = 'an exact path that is not tracked'; Glob = 'Tests/Fixtures/missing.txt' }
    ) {
        $files = @{ 'a.txt' = "ok`n"; 'Packages/p.ps1' = "ok`n"; 'Tests/Unit/u.ps1' = "ok`n"; 'Tests/Fixtures/f.txt' = "ok`n" }
        $r = Invoke-Scan (New-FixtureRepo $files -Allow ($script:Narrow + "paths = [ `"a.txt`", `"$Glob`" ]"))
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'paths entry #2 ' -Because $r.Text
        $r.Text | Should -Match 'exact tracked file' -Because 'the message says what is allowed'
    }

    It 'accepts an exact tracked file and a narrow fixture glob' {
        $files = @{ 'a.txt' = "ok`n"; 'Tests/Fixtures/sub/f.txt' = "ok`n" }
        $r = Invoke-Scan (New-FixtureRepo $files -Allow ($script:Narrow + 'paths = [ "a.txt", "Tests/Fixtures/sub/**" ]'))
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'accepts a glob under a vendored directory only when the tree has one' {
        $files = @{ 'a.txt' = "ok`n"; 'vendor/lib/x.txt' = "ok`n" }
        $r = Invoke-Scan (New-FixtureRepo $files -Allow ($script:Narrow + 'paths = [ "vendor/lib/**" ]'))
        $r.Code | Should -Be 0 -Because $r.Text
    }

    It 'accepts a missing allowlist file as an empty allowlist' {
        $r = Invoke-Scan (New-FixtureRepo @{ 'a.txt' = "x = https://example.net/`n" } -Allow $null)
        $r.Code | Should -Be 1 -Because 'nothing is allowed without the file'
    }

    It 'ships an allowlist that holds only reserved domains, known vendors, documentation ranges and resolvers' {
        $toml = [System.IO.File]::ReadAllText((Join-Path $script:SourceRoot '.identifier-allow.toml'))
        $hosts = [regex]::Match(($toml -replace '(?m)#.*$', ''), '(?s)hosts\s*=\s*\[(?<v>[^\]]*)\]').Groups['v'].Value
        $entries = [regex]::Matches($hosts, '"([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
        $entries.Count | Should -BeGreaterThan 0
        $reserved = @('example.com', 'example.org', 'example.net', 'invalid', 'test', 'example', 'localhost')
        $script = [System.IO.File]::ReadAllText($script:Scanner)
        $vendorBlock = [regex]::Match($script, '(?s)\$script:PublicVendorHost\s*=\s*@\((?<v>.*?)\)').Groups['v'].Value
        foreach ($e in $entries) {
            $bare = $e -replace '^\*\.', ''
            $ok = ($reserved -contains $bare) -or ($vendorBlock -match ("'" + [regex]::Escape($bare) + "'"))
            $ok | Should -BeTrue -Because "the allowlist entry number $([array]::IndexOf($entries, $e) + 1) must be a reserved domain or a public vendor named in the script"
        }
    }
}

Describe 'Test-TrackedIdentifiers private list' {
    It 'refuses a private list inside the work tree' {
        $repo = New-FixtureRepo @{ 'a.txt' = "ok`n" }
        $inside = Join-Path $repo 'private.txt'
        [System.IO.File]::WriteAllBytes($inside, (ConvertTo-Utf8 "fixture-entry`n"))
        $r = Invoke-Scan $repo -PrivateList $inside
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'inside the repository'
    }

    It 'fails on a missing private list file' {
        $repo = New-FixtureRepo @{ 'a.txt' = "ok`n" }
        $r = Invoke-Scan $repo -PrivateList (Join-Path $TestDrive 'no-such-list.txt')
        $r.Code | Should -Be 2 -Because $r.Text
    }

    It 'flags a literal and a regex entry from a list outside the tree, case-insensitively, without printing them' {
        $repo = New-FixtureRepo @{ 'a.txt' = "first FIXTURE-WORD here`nsecond zz-fixture-0042 here`nclean line`n"; 'Fixture-Word-Name.txt' = "x`n" }
        $list = Join-Path $TestDrive 'outside-list.txt'
        [System.IO.File]::WriteAllBytes($list, (ConvertTo-Utf8 "# comment`n`nfixture-word`nre:zz-fixture-\d{4}`n"))
        $r = Invoke-Scan $repo -PrivateList $list
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'a\.txt:1:7 private-list'
        $r.Text | Should -Match 'a\.txt:2:8 private-list'
        $r.Text | Should -Match '\(tracked path #\d+\):0:\d+ private-list' -Because 'a tracked path is checked too, reported by position'
        $r.Text | Should -Not -Match 'fixture-word|zz-fixture' -Because 'a list entry is never printed back'
        $r.Text | Should -Not -Match 'skipped: no private list'
    }

    It 'still applies the private list to a path the allowlist excludes by glob' {
        $repo = New-FixtureRepo @{ 'Tests/Fixtures/a.txt' = "has fixture-word here`n" } -Allow ($script:Narrow + 'paths = [ "Tests/Fixtures/**" ]')
        $list = Join-Path $TestDrive 'outside-list3.txt'
        [System.IO.File]::WriteAllBytes($list, (ConvertTo-Utf8 "fixture-word`n"))
        $r = Invoke-Scan $repo -PrivateList $list
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'a\.txt:1:5 private-list'
    }

    It 'does not print a private value held in the path of a file with an unresolved encoding' {
        # A valid UTF-8 body holding a control character is the unresolved signature.
        $bytes = [byte[]](0x61, 0x01, 0x62, 0x0A)
        $repo = New-FixtureRepo @{ 'fixture-word-dir/bad.txt' = $bytes; 'plain-bad.txt' = $bytes; 'a.txt' = "ok`n" }
        $list = Join-Path $TestDrive 'outside-list4.txt'
        [System.IO.File]::WriteAllBytes($list, (ConvertTo-Utf8 "fixture-word`n"))
        $r = Invoke-Scan $repo -PrivateList $list
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Not -Match 'fixture-word' -Because 'a private value in a path is never printed'
        $r.Text | Should -Match 'unresolved encoding: \(tracked path #\d+\):' -Because $r.Text
        $r.Text | Should -Match 'unresolved encoding: plain-bad\.txt:' -Because 'a path with no private value is still printed'
    }

    It 'does not print a private value held in the path of a file that has an ordinary finding' {
        # The path matches the private list and the contents hold a host outside the allowlist.
        $repo = New-FixtureRepo @{ 'fixture-word-dir/hit.ps1' = "see http://alpha.example.org/x`n" }
        $list = Join-Path $TestDrive 'outside-list5.txt'
        [System.IO.File]::WriteAllBytes($list, (ConvertTo-Utf8 "fixture-word`n"))
        $r = Invoke-Scan $repo -PrivateList $list
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Not -Match 'fixture-word' -Because 'a private value in a path is never printed'
        $r.Text | Should -Match '\(tracked path #\d+\):1:\d+ url-host' -Because $r.Text
    }

    It 'prints the path of an unresolved file when no private list is active' {
        $repo = New-FixtureRepo @{ 'fixture-word-dir/bad.txt' = ([byte[]](0x61, 0x01, 0x62, 0x0A)) }
        $r = Invoke-Scan $repo
        $r.Code | Should -Be 2 -Because $r.Text
        $r.Text | Should -Match 'unresolved encoding: fixture-word-dir/bad\.txt:'
    }

    It 'passes clean when the list has no hit' {
        $repo = New-FixtureRepo @{ 'a.txt' = "nothing here`n" }
        $list = Join-Path $TestDrive 'outside-list2.txt'
        [System.IO.File]::WriteAllBytes($list, (ConvertTo-Utf8 "not-present-anywhere`n"))
        $r = Invoke-Scan $repo -PrivateList $list
        $r.Code | Should -Be 0 -Because $r.Text
    }
}

Describe 'Test-TrackedIdentifiers on this repository' {
    It 'finds no identifier outside the allowlist in any tracked file' {
        $r = Invoke-Scan $script:SourceRoot
        $r.Code | Should -Be 0 -Because $r.Text
    }
}

Describe 'Test-TrackedIdentifiers column reporting' {
    BeforeAll {
        . (Join-Path $script:SourceRoot 'Tools/Test-TrackedIdentifiers.ps1')
    }

    It 'reports the same column with or without a leading byte order mark' {
        $line = 'see http://alpha.example.net/path' + "`n"
        $allowance = Get-IdentifierAllowance -AllowPath $null
        $plain = @(Find-IdentifierFinding -Text $line -Allowance $allowance -SkipCheck @())
        $marked = @(Find-IdentifierFinding -Text (([char]0xFEFF) + $line) -Allowance $allowance -SkipCheck @())
        $plain.Count | Should -BeGreaterThan 0
        $marked.Count | Should -Be $plain.Count
        $marked[0].Col | Should -Be $plain[0].Col -Because 'a marker that is not text must not shift the column'
    }
}
