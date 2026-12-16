#Requires -Version 5.1
# Pester tests for Packages/FileSystem/TaniumFileHash-Package.ps1

Set-StrictMode -Version 3.0

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    # SHA256 of the three bytes 'abc' (FIPS 180-2 test vector).
    $script:AbcSha256 = 'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD'
    function New-AbcFile {
        param([string]$Name)
        $Path = Join-Path $TestDrive $Name
        [System.IO.File]::WriteAllBytes($Path, [byte[]](0x61, 0x62, 0x63))
        $Path
    }
}

Describe 'ConvertFrom-TaniumUrlEncoding' {
    It 'decodes percent escapes and + as a space' {
        ConvertFrom-TaniumUrlEncoding -Value 'C%3A%5CProgram+Files%5Capp.exe' | Should -Be 'C:\Program Files\app.exe'
    }

    It 'keeps an encoded plus sign as a plus' {
        ConvertFrom-TaniumUrlEncoding -Value 'a%2Bb' | Should -Be 'a+b'
    }

    It 'leaves a plain path unchanged' {
        ConvertFrom-TaniumUrlEncoding -Value 'C:\Temp\file.txt' | Should -Be 'C:\Temp\file.txt'
    }
}

Describe 'Resolve-NativeFilePath' {
    It 'reads System32 through Sysnative from a 32-bit host on 64-bit Windows' {
        Resolve-NativeFilePath -Path 'c:\windows\system32\drivers\etc\hosts' -WindowsDirectory 'C:\Windows' -Wow64 $true |
            Should -Be 'C:\Windows\Sysnative\drivers\etc\hosts'
    }

    It 'leaves the path alone in a native host' {
        Resolve-NativeFilePath -Path 'C:\Windows\System32\kernel32.dll' -WindowsDirectory 'C:\Windows' -Wow64 $false |
            Should -Be 'C:\Windows\System32\kernel32.dll'
    }

    It 'leaves paths outside System32 alone' {
        Resolve-NativeFilePath -Path 'C:\Windows\System32Extra\a.dll' -WindowsDirectory 'C:\Windows' -Wow64 $true |
            Should -Be 'C:\Windows\System32Extra\a.dll'
        Resolve-NativeFilePath -Path 'D:\Data\a.txt' -WindowsDirectory 'C:\Windows' -Wow64 $true |
            Should -Be 'D:\Data\a.txt'
    }

    It 'reads <Path> through Sysnative from a 32-bit host' -TestCases @(
        @{ Path = 'C:/Windows/System32/notepad.exe' }
        @{ Path = '\\?\C:\Windows\System32\notepad.exe' }
        @{ Path = '\\?\C:/Windows/System32/notepad.exe' }
    ) {
        Resolve-NativeFilePath -Path $Path -WindowsDirectory 'C:\Windows' -Wow64 $true |
            Should -Be 'C:\Windows\Sysnative\notepad.exe'
    }

    It 'returns a non-System32 path with a long-path prefix unchanged' {
        Resolve-NativeFilePath -Path '\\?\D:\Data\a.txt' -WindowsDirectory 'C:\Windows' -Wow64 $true |
            Should -Be '\\?\D:\Data\a.txt'
    }

    It 'leaves a path alone when WINDIR is absent' {
        Resolve-NativeFilePath -Path 'C:\Windows\System32\notepad.exe' -WindowsDirectory $null -Wow64 $true |
            Should -Be 'C:\Windows\System32\notepad.exe'
    }
}

Describe 'Get-TaniumFileHash' {
    It 'outputs the hash of the decoded path' {
        $Path = New-AbcFile -Name 'abc file.txt'

        Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString($Path)) -HashType SHA256 | Should -Be $script:AbcSha256
    }

    It 'treats wildcard characters in the path literally' {
        $Path = New-AbcFile -Name 'abc[1].txt'

        Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString($Path)) -HashType MD5 | Should -Be '900150983CD24FB0D6963F7D28E17F72'
    }

    It 'accepts a lower-case hash type' {
        $Path = New-AbcFile -Name 'abc lower.txt'
        Mock Get-FileHash { [pscustomobject]@{ Hash = 'FEEDFACE' } }

        Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString($Path)) -HashType sha256 | Should -Be 'FEEDFACE'
        Should -Invoke Get-FileHash -Times 1 -Exactly -ParameterFilter { $Algorithm -eq 'sha256' }
    }

    It 'writes one row and no hash when the path does not exist' {
        $Out = Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString((Join-Path $TestDrive 'missing.txt'))) -HashType SHA256 -ErrorAction SilentlyContinue -ErrorVariable Failure

        @($Out).Count | Should -Be 1
        $Out | Should -Be 'Error: File not found'
        @($Failure).Count | Should -BeGreaterOrEqual 1
        "$Failure" | Should -Be 'Could not get the file hash'
    }

    It 'writes one row and no hash when the path is a directory' {
        $Directory = Join-Path $TestDrive 'folder'
        $null = New-Item -Path $Directory -ItemType Directory

        $Out = Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString($Directory)) -HashType SHA256 -ErrorAction SilentlyContinue -ErrorVariable Failure

        @($Out).Count | Should -Be 1
        $Out | Should -Be 'Error: File not found'
        @($Failure).Count | Should -BeGreaterOrEqual 1
        "$Failure" | Should -Be 'Could not get the file hash'
    }

    It 'writes the unsupported-hash-type row when the hash type is invalid, even when the path exists' {
        $Path = New-AbcFile -Name 'abc invalid.txt'

        $Out = Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString($Path)) -HashType 'NOTREAL' -ErrorAction SilentlyContinue -ErrorVariable Failure

        @($Out).Count | Should -Be 1
        $Out | Should -Be 'Error: Unsupported hash type'
        @($Failure).Count | Should -BeGreaterOrEqual 1
        "$Failure" | Should -Be 'Unsupported hash type: NOTREAL'
    }

    It 'writes the unsupported-hash-type row when the hash type is invalid and the path is missing' {
        $Out = Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString((Join-Path $TestDrive 'missing.txt'))) -HashType 'NOTREAL' -ErrorAction SilentlyContinue -ErrorVariable Failure

        @($Out).Count | Should -Be 1
        $Out | Should -Be 'Error: Unsupported hash type'
        @($Failure).Count | Should -BeGreaterOrEqual 1
    }

    It 'writes the could-not-hash row and an error when Get-FileHash throws' {
        Mock Test-Path { $true }
        Mock Get-FileHash { throw 'access denied' }

        $Out = Get-TaniumFileHash -EncodedPath 'C%3A%5CWindows%5Cnotepad.exe' -HashType SHA256 -ErrorAction SilentlyContinue -ErrorVariable Failure

        @($Out).Count | Should -Be 1
        $Out | Should -Be 'Error: Could not get the file hash'
        # The thrown message reaches the error stream only inside the written error, never the success row.
        @($Failure | Where-Object { "$_" -eq 'Could not get the file hash: access denied' }).Count | Should -Be 1
    }

    It 'reaches the catch and its row when Get-FileHash fails non-terminating' {
        Set-StrictMode -Off
        Mock Test-Path { $true }
        Mock Get-FileHash { Write-Error 'access denied' }

        $Out = Get-TaniumFileHash -EncodedPath 'C%3A%5CWindows%5Cnotepad.exe' -HashType SHA256 -ErrorAction SilentlyContinue -ErrorVariable Failure

        @($Out).Count | Should -Be 1
        $Out | Should -Be 'Error: Could not get the file hash'
        @($Failure).Count | Should -BeGreaterOrEqual 1
    }

    It 'writes the unsupported-type row before the error when ErrorAction is Stop' {
        $Rows = @()
        $Caught = $false
        try {
            Get-TaniumFileHash -EncodedPath 'x' -HashType 'NOTREAL' -ErrorAction Stop | ForEach-Object { $Rows += $_ }
        }
        catch {
            $Caught = $true
        }

        $Caught | Should -Be $true
        @($Rows).Count | Should -Be 1
        $Rows[0] | Should -Be 'Error: Unsupported hash type'
    }

    It 'writes the not-found row before the error when ErrorAction is Stop' {
        $Rows = @()
        $Caught = $false
        try {
            Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString((Join-Path $TestDrive 'missing.txt'))) -HashType SHA256 -ErrorAction Stop | ForEach-Object { $Rows += $_ }
        }
        catch {
            $Caught = $true
        }

        $Caught | Should -Be $true
        @($Rows).Count | Should -Be 1
        $Rows[0] | Should -Be 'Error: File not found'
    }

    It 'writes the could-not-hash row before the error when ErrorAction is Stop' {
        Mock Test-Path { $true }
        Mock Get-FileHash { throw 'access denied' }

        $Rows = @()
        $Caught = $false
        try {
            Get-TaniumFileHash -EncodedPath 'x' -HashType SHA256 -ErrorAction Stop | ForEach-Object { $Rows += $_ }
        }
        catch {
            $Caught = $true
        }

        $Caught | Should -Be $true
        @($Rows).Count | Should -Be 1
        $Rows[0] | Should -Be 'Error: Could not get the file hash'
    }

    It 'writes a single success row and nothing else' {
        Mock Test-Path { $true }
        Mock Get-FileHash { [pscustomobject]@{ Hash = 'FEEDFACE' } }

        $Out = Get-TaniumFileHash -EncodedPath 'C%3A%5CWindows%5Cnotepad.exe' -HashType SHA256

        @($Out).Count | Should -Be 1
        $Out | Should -Be 'FEEDFACE'
    }

    It 'hashes a System32 path through Sysnative from a 32-bit host on 64-bit Windows' {
        $SavedArch = $env:PROCESSOR_ARCHITEW6432
        $SavedWindir = $env:WINDIR
        try {
            $env:PROCESSOR_ARCHITEW6432 = 'AMD64'
            $env:WINDIR = 'C:\Windows'
            Mock Test-Path { $true }
            Mock Get-FileHash { [pscustomobject]@{ Hash = 'FEEDFACE' } }

            Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString('C:\Windows\System32\notepad.exe')) -HashType SHA256 | Should -Be 'FEEDFACE'
            Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq 'C:\Windows\Sysnative\notepad.exe' }
            Should -Invoke Get-FileHash -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq 'C:\Windows\Sysnative\notepad.exe' -and $Algorithm -eq 'SHA256' }
        }
        finally {
            $env:PROCESSOR_ARCHITEW6432 = $SavedArch
            $env:WINDIR = $SavedWindir
        }
    }

    It 'accepts MACTripleDES and RIPEMD160 on Windows PowerShell 5.1' -Skip:($PSVersionTable.PSEdition -ne 'Desktop') {
        Mock Test-Path { $true }
        Mock Get-FileHash { [pscustomobject]@{ Hash = 'FEEDFACE' } }

        Get-TaniumFileHash -EncodedPath 'C%3A%5Cx' -HashType MACTripleDES | Should -Be 'FEEDFACE'
        Get-TaniumFileHash -EncodedPath 'C%3A%5Cx' -HashType RIPEMD160 | Should -Be 'FEEDFACE'
    }

    It 'rejects MACTripleDES and RIPEMD160 on PowerShell 7' -Skip:($PSVersionTable.PSEdition -ne 'Core') {
        Get-TaniumFileHash -EncodedPath 'C%3A%5Cx' -HashType MACTripleDES -ErrorAction SilentlyContinue -ErrorVariable First | Should -Be 'Error: Unsupported hash type'
        Get-TaniumFileHash -EncodedPath 'C%3A%5Cx' -HashType RIPEMD160 -ErrorAction SilentlyContinue -ErrorVariable Second | Should -Be 'Error: Unsupported hash type'
    }

    It 'does not resolve Sysnative when PROCESSOR_ARCHITEW6432 is absent' {
        $SavedArch = $env:PROCESSOR_ARCHITEW6432
        try {
            Remove-Item -LiteralPath Env:\PROCESSOR_ARCHITEW6432 -ErrorAction SilentlyContinue
            Mock Test-Path { $true }
            Mock Get-FileHash { [pscustomobject]@{ Hash = 'FEEDFACE' } }

            Get-TaniumFileHash -EncodedPath ([uri]::EscapeDataString('C:\Windows\System32\notepad.exe')) -HashType SHA256 | Should -Be 'FEEDFACE'
            Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq 'C:\Windows\System32\notepad.exe' }
        }
        finally {
            $env:PROCESSOR_ARCHITEW6432 = $SavedArch
        }
    }
}

Describe 'TaniumFileHash-Package.ps1' {
    BeforeAll {
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
        $script:Strings = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true) | ForEach-Object { $_.Value })
    }

    It 'declares a param block with Path and HashType, both Mandatory' {
        $parameters = @($script:Ast.ParamBlock.Parameters)
        $parameters.Count | Should -Be 2
        $names = @($parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $names | Should -Contain 'Path'
        $names | Should -Contain 'HashType'

        foreach ($name in 'Path', 'HashType') {
            $param = @($parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $name })
            $param.Count | Should -Be 1
            $parameterAttr = @($param[0].Attributes | Where-Object {
                    $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -eq 'Parameter'
                })
            $parameterAttr.Count | Should -Be 1 -Because "$name must declare a Parameter attribute"
            $mandatory = @($parameterAttr[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'Mandatory' })
            $mandatory.Count | Should -Be 1 -Because "$name must be Mandatory"
        }
    }

    It 'keeps FilePath as an alias of Path' {
        $path = @($script:Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Path' })
        $path.Count | Should -Be 1
        $alias = @($path[0].Attributes | Where-Object { $_.TypeName.Name -eq 'Alias' })
        $alias.Count | Should -Be 1
        @($alias[0].PositionalArguments | ForEach-Object { $_.Value }) | Should -Contain 'FilePath'
    }

    It 'binds -<Name> to $Path' -TestCases @(
        @{ Name = 'Path' }
        @{ Name = 'FilePath' }
    ) {
        # Only the param block is compiled, so the script body never runs.
        $probe = [scriptblock]::Create("[CmdletBinding()]`n$($script:Ast.ParamBlock.Extent.Text)`n`$Path")
        $arguments = @{ $Name = 'C%3A%5CTemp%5Cfile.txt'; HashType = 'SHA256' }
        (& $probe @arguments) | Should -Be 'C%3A%5CTemp%5Cfile.txt'
    }

    It 'passes -EncodedPath $Path and -HashType $HashType to Get-TaniumFileHash' {
        $TopLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $Call = @($TopLevel | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-TaniumFileHash' }, $true) })
        $Call.Count | Should -Be 1

        $bindings = @{}
        $elements = @($Call[0].CommandElements)
        for ($i = 0; $i -lt $elements.Count; $i++) {
            if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst]) {
                $bindings[$elements[$i].ParameterName] = $elements[$i + 1].Extent.Text
            }
        }

        $bindings['EncodedPath'] | Should -Be '$Path'
        $bindings['HashType'] | Should -Be '$HashType'
    }

    It 'exits 1 when the hash call writes an error' {
        $TopLevel = @($script:Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
        $Call = @($TopLevel | ForEach-Object { $_.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-TaniumFileHash' }, $true) })
        $Call.Count | Should -Be 1
        $ErrorVariable = @($Call[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'ErrorVariable' })
        $ErrorVariable.Count | Should -Be 1
        $VariableName = $Call[0].CommandElements[$Call[0].CommandElements.IndexOf($ErrorVariable[0]) + 1].Value

        $Guard = @($TopLevel | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] })
        $Guard.Count | Should -Be 1
        $Guard[0].Clauses[0].Item1.Extent.Text | Should -Be "`$$VariableName"
        $Exit = @($Guard[0].Clauses[0].Item2.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true))
        $Exit.Count | Should -Be 1
        $Exit[0].Pipeline.Extent.Text | Should -Be '1'
    }

    It 'declares Get-TaniumFileHash as an advanced function, so -ErrorVariable binds' {
        $Function = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-TaniumFileHash' }, $true))
        $Function.Count | Should -Be 1
        $Binding = @($Function[0].Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' })
        $Binding.Count | Should -Be 1 -Because 'the top-level exit code depends on -ErrorVariable, a common parameter'
    }

    It 'never launches powershell.exe or another PowerShell' {
        $Names = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $Names + $script:Strings | Where-Object { $_ -match 'powershell(\.exe)?$|pwsh|EncodedCommand' } | Should -BeNullOrEmpty
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.InvocationOperator -ne 'Unknown' }, $true)) | Should -BeNullOrEmpty
    }

    It 'does not load System.Web' {
        $script:Ast.Extent.Text | Should -Not -Match 'LoadWithPartialName|System\.Web'
    }

    It 'requires Windows PowerShell 5.1 and strict mode 3.0' {
        $script:Ast.Extent.Text | Should -Match '(?m)^#Requires -Version 5\.1'
        $script:Ast.Extent.Text | Should -Match 'Set-StrictMode -Version 3\.0'
    }

    It 'uses no Write-Host, Start-Sleep, or state-changing command' {
        $forbidden = 'Write-Host', 'Start-Sleep', 'Set-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Set-ItemProperty', 'Start-Process'
        foreach ($name in $forbidden) {
            @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $name }, $true)).Count |
                Should -Be 0 -Because "$name must not appear in a read-only package"
        }
    }

    It 'has no empty catch block' {
        $catchBlocks = @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true))
        foreach ($catch in $catchBlocks) {
            @($catch.Body.Statements).Count | Should -BeGreaterThan 0 -Because 'an empty catch is forbidden'
        }
    }
}
