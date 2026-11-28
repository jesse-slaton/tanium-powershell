#Requires -Version 5.1
# Pester tests for Sensors/GetGeoIP-Sensor.ps1

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)
}

Describe 'Get-GeoIP' {
    BeforeEach {
        Mock Write-Progress { }
        Mock Invoke-RestMethod {
            [pscustomobject]@{
                status      = 'success'
                Country     = 'Testland'
                CountryCode = 'TL'
                Region      = 'TestRegion'
                RegionName  = 'TestRegionName'
                City        = 'Testville'
                Zip         = '12345'
                Org         = 'TestOrg'
                ISP         = 'TestISP'
                as          = 'AS123'
                Query       = '8.8.8.8'
                Lat         = 1.0
                Lon         = 2.0
                TimeZone    = 'Test/Zone'
            }
        }
    }

    It 'looks up a valid address: <Address>' -ForEach @(
        @{ Address = '8.8.8.8' }
        @{ Address = '0.0.0.0' }
        @{ Address = '255.255.255.255' }
        @{ Address = '10.0.200.249' }
    ) {
        $result = Get-GeoIP -IPAddress $Address
        $result.IPAddress | Should -Be $Address
        $result.Country | Should -Be 'Testland'
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $Uri -eq "http://ip-api.com/json/$Address" }
    }

    It 'rejects <Address>, which is not a whole IPv4 address' -ForEach @(
        @{ Address = 'x8.8.8.8' }
        @{ Address = '8.8.8.8 and more' }
        @{ Address = 'http://8.8.8.8/' }
        @{ Address = '256.1.1.1' }
        @{ Address = '1.2.3.300' }
        @{ Address = '1.2.3.4.5' }
        @{ Address = "1.2.3.4`n" }
        @{ Address = '1.2.3' }
        @{ Address = '2001:db8::1' }
        @{ Address = '010.001.0.1' }
        @{ Address = '01.2.3.4' }
    ) {
        { Get-GeoIP -IPAddress $Address } | Should -Throw -ErrorId 'ParameterArgumentValidationError,Get-GeoIP'
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
    }

    It 'rejects an address that uses Arabic-Indic digits' {
        # U+0661 .. U+0664 (ARABIC-INDIC DIGIT ONE .. FOUR), built from code points so the
        # test file stays ASCII; \d would match these, [0-9] must not.
        $address = (1..4 | ForEach-Object { [char](0x0660 + $_) }) -join '.'
        { Get-GeoIP -IPAddress $address } | Should -Throw -ErrorId 'ParameterArgumentValidationError,Get-GeoIP'
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
    }

    It 'returns a defined error row and moves on when a lookup writes an error' {
        Mock Invoke-RestMethod { Write-Error 'service unavailable' } -ParameterFilter { $Uri -like '*/1.1.1.1' }
        $result = @(Get-GeoIP -IPAddress '1.1.1.1', '8.8.8.8' -WarningVariable warnings -WarningAction SilentlyContinue)
        @($warnings).Count | Should -Be 1
        "$($warnings[0])" | Should -Be '1.1.1.1 : service unavailable'
        $result.Count | Should -Be 2
        $result[0].IPAddress | Should -Be '1.1.1.1'
        $result[0].Error | Should -Be 'service unavailable'
        $result[1].IPAddress | Should -Be '8.8.8.8'
        $result[1].Country | Should -Be 'Testland'
    }

    It 'returns a defined error row when a lookup throws' {
        Mock Invoke-RestMethod { throw 'no network' }
        $result = Get-GeoIP -IPAddress '8.8.8.8' -WarningVariable warnings -WarningAction SilentlyContinue
        @($result).Count | Should -Be 1
        $result.IPAddress | Should -Be '8.8.8.8'
        $result.Error | Should -Be 'no network'
        "$($warnings[0])" | Should -Be '8.8.8.8 : no network'
    }

    It 'returns a defined error row for an empty response body' {
        Mock Invoke-RestMethod { $null }
        $result = Get-GeoIP -IPAddress '8.8.8.8' -WarningAction SilentlyContinue
        @($result).Count | Should -Be 1
        $result.IPAddress | Should -Be '8.8.8.8'
        $result.Error | Should -Be 'empty response body'
    }

    It 'returns a defined error row for an HTML string body' {
        Mock Invoke-RestMethod { '<html><body>not json</body></html>' }
        $result = Get-GeoIP -IPAddress '8.8.8.8' -WarningAction SilentlyContinue
        @($result).Count | Should -Be 1
        $result.IPAddress | Should -Be '8.8.8.8'
        $result.Error | Should -Be 'unexpected response type ''String'''
    }

    It 'returns a defined error row when the service reports status fail with HTTP 200' {
        Mock Invoke-RestMethod { [pscustomobject]@{ status = 'fail'; message = 'reserved range' } }
        $result = Get-GeoIP -IPAddress '10.0.0.1' -WarningAction SilentlyContinue
        @($result).Count | Should -Be 1
        $result.IPAddress | Should -Be '10.0.0.1'
        $result.Error | Should -Be 'reserved range'
    }

    It 'returns a defined error row when the status field is not a string' {
        Mock Invoke-RestMethod { [pscustomobject]@{ status = @() } }
        $result = Get-GeoIP -IPAddress '8.8.8.8' -WarningAction SilentlyContinue
        @($result).Count | Should -Be 1
        $result.IPAddress | Should -Be '8.8.8.8'
        $result.Error | Should -Be 'status is not a string'
    }

    It 'makes one bounded attempt per address and never sleeps' {
        Mock Start-Sleep { }
        $null = Get-GeoIP -IPAddress '8.8.8.8', '1.1.1.1'
        Should -Invoke Invoke-RestMethod -Times 2 -Exactly -ParameterFilter { $TimeoutSec -eq 10 }
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }
}

Describe 'Get-GeoIP help examples' {
    It 'uses only commands that exist on Windows' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
        $function = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-GeoIP' }, $true)
        $examples = @($function.GetHelpContent().Examples)
        $examples.Count | Should -BeGreaterThan 0

        # Built-in Windows commands that are missing off Windows, so Get-Command cannot confirm them here.
        $windowsOnly = @('Get-NetTCPConnection')
        $unknown = foreach ($example in $examples) {
            $exampleAst = [System.Management.Automation.Language.Parser]::ParseInput($example, [ref]$tokens, [ref]$errors)
            foreach ($command in $exampleAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = $command.GetCommandName()
                if ($name -and $name -ne 'Get-GeoIP' -and $windowsOnly -notcontains $name -and -not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                    $name
                }
            }
        }
        @($unknown) | Should -BeNullOrEmpty
    }
}

Describe 'GetGeoIP-Sensor.ps1 entrypoint' {
    It 'has a dot-source-guarded top-level entrypoint that emits a row and a defined exit code' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)

        # The entrypoint is a top-level if statement (outside the function body), so
        # Get-ScriptFunctionDefinition never extracts it and the function tests never run it.
        $entrypoints = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] })
        $entrypoints.Count | Should -Be 1

        $entrypointText = $entrypoints[0].Extent.Text
        # Guarded so dot-sourcing only defines the function and makes no request.
        $entrypointText | Should -Match '\$MyInvocation\.InvocationName'
        # Emits one pipe-delimited row and a defined exit code.
        $entrypointText | Should -Match '\|'
        $entrypointText | Should -Match 'exit 0'
        $entrypointText | Should -Match 'exit 1'
    }
}
