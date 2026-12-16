#Requires -Version 5.1
# Pester tests for Admin/Get-AttachedMonitorInfo-Sensor.ps1

BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'TestHelpers.psm1') -Force
    $script:Target = Resolve-ScriptUnderTest -Name $PSCommandPath
    if ($script:Target.Status -ne 'Found') { throw $script:Target.Message }
    Register-CommandStub -Name Get-CimInstance -Parameter Namespace, ClassName, Filter, ComputerName, OperationTimeoutSec
    . (Get-ScriptFunctionDefinition -Path $script:Target.Path)

    # Stands in for a CimException: a real one gets its NativeErrorCode from WMI and cannot
    # be built with a chosen code. The script reads only the NativeErrorCode property.
    if (-not ('TestCimLikeException' -as [type])) {
        Add-Type -TypeDefinition @'
public class TestCimLikeException : System.Exception {
    private readonly string code;
    public TestCimLikeException(string code, string message) : base(message) { this.code = code; }
    public string NativeErrorCode { get { return code; } }
}
'@
    }

    function ConvertTo-EdidBytes {
        param ([string]$Text)
        [byte[]][System.Text.Encoding]::ASCII.GetBytes($Text + [char]0)
    }

    # One monitor per computer; its serial number is the computer name, so results can be told apart.
    function Set-MonitorMock {
        Mock Get-CimInstance {
            $name = if ($ComputerName) { $ComputerName } else { 'LOCAL' }
            [pscustomobject]@{
                InstanceName = "DISPLAY\HPN3401\$name"
                ManufacturerName = ConvertTo-EdidBytes 'HPN'
                UserFriendlyName = ConvertTo-EdidBytes 'HP E243i'
                UserFriendlyNameLength = 8
                SerialNumberID = ConvertTo-EdidBytes $name
                WeekOfManufacture = 29
                YearOfManufacture = 2017
            }
        } -ParameterFilter { $ClassName -eq 'WMIMonitorID' }
        Mock Get-CimInstance { [pscustomobject]@{ MaxHorizontalImageSize = 52; MaxVerticalImageSize = 32 } } -ParameterFilter { $ClassName -eq 'WmiMonitorBasicDisplayParams' }
        Mock Get-CimInstance { [pscustomobject]@{ VideoOutputTechnology = 10 } } -ParameterFilter { $ClassName -eq 'WmiMonitorConnectionParams' }
        Mock Get-CimInstance {
            [pscustomobject]@{
                MonitorSourceModes = @(
                    [pscustomobject]@{ HorizontalActivePixels = 1280; VerticalActivePixels = 1024 }
                    [pscustomobject]@{ HorizontalActivePixels = 1920; VerticalActivePixels = 1200 }
                )
            }
        } -ParameterFilter { $ClassName -eq 'WmiMonitorListedSupportedSourceModes' }
    }
}

AfterAll {
    Remove-CommandStub -Name Get-CimInstance
}

Describe 'Get-MonitorInfo' {
    BeforeEach {
        Set-MonitorMock
    }

    It 'reports a single monitor when Get-CimInstance returns one object, not an array' {
        $result = @(Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{ HPN = 'HP' })
        $result.Count | Should -Be 1
        $result[0].Manufacturer | Should -Be 'HP'
        $result[0].Model | Should -Be 'HP E243i'
        $result[0].SerialNumber | Should -Be 'PC01'
        $result[0].Week | Should -Be 29
        $result[0].Year | Should -Be 2017
        $result[0].Connection | Should -Be 'Displayport'
        $result[0].Size | Should -Be '24'
        $result[0].MaxResolution | Should -Be '1920x1200'
    }

    It 'reports empty Size, Connection and MaxResolution when those classes return nothing' {
        Mock Get-CimInstance { } -ParameterFilter { $ClassName -eq 'WmiMonitorBasicDisplayParams' }
        Mock Get-CimInstance { } -ParameterFilter { $ClassName -eq 'WmiMonitorConnectionParams' }
        Mock Get-CimInstance { } -ParameterFilter { $ClassName -eq 'WmiMonitorListedSupportedSourceModes' }
        $result = @(Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{ HPN = 'HP' })
        $result.Count | Should -Be 1
        $result[0].Model | Should -Be 'HP E243i'
        $result[0].Size | Should -BeNullOrEmpty
        $result[0].Connection | Should -BeNullOrEmpty
        $result[0].MaxResolution | Should -BeNullOrEmpty
    }

    It 'reports multiple monitors when Get-CimInstance returns an array' {
        Mock Get-CimInstance {
            @(
                [pscustomobject]@{
                    InstanceName = 'DISPLAY\HPN3401\A'
                    ManufacturerName = ConvertTo-EdidBytes 'HPN'
                    UserFriendlyName = ConvertTo-EdidBytes 'HP E243i'
                    UserFriendlyNameLength = 8
                    SerialNumberID = ConvertTo-EdidBytes 'SERA'
                    WeekOfManufacture = 29
                    YearOfManufacture = 2017
                }
                [pscustomobject]@{
                    InstanceName = 'DISPLAY\DEL1234\B'
                    ManufacturerName = ConvertTo-EdidBytes 'DEL'
                    UserFriendlyName = ConvertTo-EdidBytes 'Dell U2412M'
                    UserFriendlyNameLength = 10
                    SerialNumberID = ConvertTo-EdidBytes 'SERB'
                    WeekOfManufacture = 30
                    YearOfManufacture = 2018
                }
            )
        } -ParameterFilter { $ClassName -eq 'WMIMonitorID' }
        $result = @(Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{ HPN = 'HP'; DEL = 'Dell' })
        $result.Count | Should -Be 2
        @($result.SerialNumber) | Should -Be @('SERA', 'SERB')
        @($result.Manufacturer) | Should -Be @('HP', 'Dell')
    }

    It 'returns nothing when the computer has no monitors' {
        Mock Get-CimInstance { } -ParameterFilter { $ClassName -eq 'WMIMonitorID' }
        $result = @(Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{})
        $result.Count | Should -Be 0
    }

    It 'treats a NotSupported WMI error as no monitors' {
        Mock Get-CimInstance { throw (New-Object TestCimLikeException 'NotSupported', 'Not supported') } -ParameterFilter { $ClassName -eq 'WMIMonitorID' }
        $output = @(Get-MonitorInfo -Computer 'VM01' -Verbose 2>&1 4>&1)
        @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) | Should -BeNullOrEmpty
        @($output | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] -and "$_" -like 'No monitor data on VM01:*not supported*' }).Count | Should -Be 1
    }

    It 'reports a computer that cannot be queried as a non-terminating error naming it' {
        Mock Get-CimInstance { Write-Error 'The WinRM client cannot process the request.' } -ParameterFilter { $ClassName -eq 'WMIMonitorID' }
        $output = @(Get-MonitorInfo -Computer 'BAD01' -ManufacturerHash @{} -ErrorAction Continue 2>&1)
        $errors = @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $errors.Count | Should -Be 1
        "$($errors[0])" | Should -BeLike '*BAD01*WinRM client cannot process*'
        $errors[0].TargetObject | Should -Be 'BAD01'
    }

    It 'reports a query that throws as an error naming the computer' {
        Mock Get-CimInstance { throw 'Access denied.' } -ParameterFilter { $ClassName -eq 'WMIMonitorID' }
        $null = Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{} -ErrorAction SilentlyContinue -ErrorVariable failures
        "$(@($failures)[-1])" | Should -BeLike 'Cannot read monitor data from PC01: *Access denied.*'
    }

    It 'adds a Computer property only when -IncludeComputer is set' {
        $with = Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{ HPN = 'HP' } -IncludeComputer
        $with.Computer | Should -Be 'PC01'
        $without = Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{ HPN = 'HP' }
        $without.PSObject.Properties.Name | Should -Not -Contain 'Computer'
    }

    It 'queries the local computer without -ComputerName' {
        $null = Get-MonitorInfo -Computer 'localhost' -ManufacturerHash @{ HPN = 'HP' }
        Should -Invoke Get-CimInstance -Times 1 -Exactly -ParameterFilter { $ClassName -eq 'WMIMonitorID' -and -not $ComputerName }
    }

    It 'writes one pipe-delimited line per monitor to the success stream in Delimited mode' {
        $result = @(Get-MonitorInfo -Computer 'PC01' -OutputFormat Delimited -ManufacturerHash @{ HPN = 'HP' })
        $result.Count | Should -Be 1
        $result[0] | Should -Be 'HP|HP E243i|PC01|29|2017|Displayport|24|1920x1200|DISPLAY\HPN3401\PC01'
    }

    It 'passes -OperationTimeoutSec to every Get-CimInstance call' {
        $null = Get-MonitorInfo -Computer 'PC01' -ManufacturerHash @{ HPN = 'HP' }
        Should -Invoke Get-CimInstance -Times 4 -Exactly -ParameterFilter { $OperationTimeoutSec -eq 30 }
    }
}

Describe 'Get-AttachedMonitorInfo-Sensor.ps1 dictionary selection' {
    # Runs the whole script. Test-Path and Import-Csv are mocked, so the test records which CSV
    # path the script probes and sees the CSV's entry win over the built-in table.
    BeforeEach {
        Set-MonitorMock
        Mock Test-Path { $true } -ParameterFilter { $LiteralPath -like '*.csv' }
        Mock Import-Csv { [pscustomobject]@{ '#Fields:ID' = 'HPN'; Manufacturer = 'FromCsv' } }
        $script:ExplicitCsv = Join-Path $TestDrive 'explicit.csv'
        $script:Computer = 'PC01'
    }

    It 'reads no CSV and uses the built-in table when neither dictionary parameter is passed' {
        $result = @(& $script:Target.Path -ComputerName $script:Computer)
        $result | Should -HaveCount 1
        $result[0].Manufacturer | Should -Not -Be 'FromCsv'
        Should -Invoke Test-Path -Times 0 -Exactly -ParameterFilter { $LiteralPath -like '*.csv' }
        Should -Invoke Import-Csv -Times 0 -Exactly
    }

    It 'reads the VendorName folder dictionary when only -VendorName is passed' {
        $result = @(& $script:Target.Path -ComputerName $script:Computer -VendorName 'Acme')
        $result[0].Manufacturer | Should -Be 'FromCsv'
        Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq 'C:\Acme\Dictionaries\edid_manufacturers.csv' }
    }

    It 'reads -ManufacturerCsvPath, not the -VendorName path, when both are passed' {
        $result = @(& $script:Target.Path -ComputerName $script:Computer -ManufacturerCsvPath $script:ExplicitCsv -VendorName 'Acme')
        $result[0].Manufacturer | Should -Be 'FromCsv'
        Should -Invoke Test-Path -Times 1 -Exactly -ParameterFilter { $LiteralPath -eq $script:ExplicitCsv }
        Should -Invoke Test-Path -Times 0 -Exactly -ParameterFilter { $LiteralPath -like '*Acme*' }
    }
}

Describe 'Get-AttachedMonitorInfo-Sensor.ps1 parameter names' {
    BeforeEach { Set-MonitorMock }

    It 'names the helper parameter ComputerName and keeps Computer as an alias' {
        $parameter = (Get-Command Get-MonitorInfo).Parameters['ComputerName']
        $parameter | Should -Not -BeNullOrEmpty
        $parameter.Aliases | Should -Contain 'Computer'
        (Get-Command Get-MonitorInfo).Parameters.ContainsKey('Computer') | Should -BeFalse
    }

    It 'binds the helper by -<Name> and keeps the Computer output property' -TestCases @(
        @{ Name = 'ComputerName' }
        @{ Name = 'Computer' }
    ) {
        $arguments = @{ $Name = 'PC01'; ManufacturerHash = @{ HPN = 'HP' }; IncludeComputer = $true }
        $result = Get-MonitorInfo @arguments
        $result.Computer | Should -Be 'PC01'
    }

    It 'gives the script ComputerName the Name and DNSHostName aliases' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$null, [ref]$null)
        $parameter = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ComputerName' })
        $parameter.Count | Should -Be 1
        $alias = @($parameter[0].Attributes | Where-Object { $_.TypeName.Name -eq 'Alias' })
        $alias.Count | Should -Be 1
        $values = @($alias[0].PositionalArguments | ForEach-Object { $_.Value })
        $values | Should -Contain 'Name'
        $values | Should -Contain 'DNSHostName'
    }

    It 'binds piped objects by their <Property> property' -TestCases @(
        @{ Property = 'Name' }
        @{ Property = 'DNSHostName' }
        @{ Property = 'ComputerName' }
    ) {
        # The script runs with Get-CimInstance mocked, so no machine is queried.
        $objects = @(
            [pscustomobject]@{ $Property = 'PC01' }
            [pscustomobject]@{ $Property = 'PC02' }
        )
        $result = @($objects | & $script:Target.Path)
        $result | Should -HaveCount 2
        @($result.Computer) | Should -Be @('PC01', 'PC02')
    }
}

Describe 'Import-ManufacturerCsv' {
    It 'adds CSV entries and overrides built-in entries' {
        # Import-Csv skips lines that start with '#', so a real '#Fields:ID' header line is
        # dropped and that column cannot come from a real file. Mock Import-Csv to return the
        # columns the script reads, so the merge (and the override) is what is under test.
        Mock Import-Csv {
            [pscustomobject]@{ '#Fields:ID' = 'XYZ'; Manufacturer = 'TestCorp' }
            [pscustomobject]@{ '#Fields:ID' = 'HPN'; Manufacturer = 'OverriddenHP' }
        }
        $csv = Join-Path $TestDrive 'edid.csv'
        Set-Content -LiteralPath $csv -Value 'anything'
        $hash = Import-ManufacturerCsv -Path $csv -ManufacturerHash @{ HPN = 'HP'; ABC = 'Abc' }
        $hash['XYZ'] | Should -Be 'TestCorp'
        $hash['HPN'] | Should -Be 'OverriddenHP'
        $hash['ABC'] | Should -Be 'Abc'
    }

    It 'returns the built-in table unchanged when the CSV is missing' {
        $hash = Import-ManufacturerCsv -Path (Join-Path $TestDrive 'no-such-file.csv') -ManufacturerHash @{ HPN = 'HP' }
        $hash['HPN'] | Should -Be 'HP'
    }

    It 'keeps the built-in table and warns when the CSV cannot be read' {
        Mock Import-Csv { throw 'read error' }
        $csv = Join-Path $TestDrive 'bad.csv'
        Set-Content -LiteralPath $csv -Value 'anything'
        $hash = @{ HPN = 'HP' }
        $result = Import-ManufacturerCsv -Path $csv -ManufacturerHash $hash -WarningVariable warnings -WarningAction SilentlyContinue
        @($warnings).Count | Should -Be 1
        "$($warnings[0])" | Should -BeLike 'Cannot read the manufacturer CSV*bad.csv*read error*'
        $result['HPN'] | Should -Be 'HP'
    }

    It 'leaves the built-in table unchanged when the CSV fails part-way through' {
        Mock Import-Csv {
            [pscustomobject]@{ '#Fields:ID' = 'HPN'; Manufacturer = 'OverriddenHP' }
            throw 'malformed row'
        }
        $csv = Join-Path $TestDrive 'halfbad.csv'
        Set-Content -LiteralPath $csv -Value 'anything'
        $result = Import-ManufacturerCsv -Path $csv -ManufacturerHash @{ HPN = 'HP' } -WarningVariable warnings -WarningAction SilentlyContinue
        @($warnings).Count | Should -Be 1
        $result['HPN'] | Should -Be 'HP'
        $result.Count | Should -Be 1
    }

    It 'warns instead of passing through a non-terminating read error' {
        # Import-Csv reports some read failures as non-terminating errors; without
        # -ErrorAction Stop they bypass the catch and the documented warning.
        Mock Import-Csv { Write-Error 'non-terminating read error' }
        $csv = Join-Path $TestDrive 'partial.csv'
        Set-Content -LiteralPath $csv -Value 'anything'
        $result = Import-ManufacturerCsv -Path $csv -ManufacturerHash @{ HPN = 'HP' } -WarningVariable warnings -WarningAction SilentlyContinue -ErrorAction SilentlyContinue
        @($warnings).Count | Should -Be 1
        "$($warnings[0])" | Should -BeLike 'Cannot read the manufacturer CSV*partial.csv*non-terminating read error*'
        $result['HPN'] | Should -Be 'HP'
    }
}

Describe 'Script contract (AST)' {
    BeforeAll {
        $tokens = $null
        $errors = $null
        $script:ContractAst = [System.Management.Automation.Language.Parser]::ParseFile($script:Target.Path, [ref]$tokens, [ref]$errors)
        $script:ContractErrors = @($errors)
        $script:ContractParams = @($script:ContractAst.ParamBlock.Parameters)
    }

    It 'parses without syntax errors' {
        $script:ContractErrors.Count | Should -Be 0
    }

    It 'binds ComputerName from the pipeline by value and by property name' {
        $p = $script:ContractParams | Where-Object { $_.Name.VariablePath.UserPath -eq 'ComputerName' }
        $p | Should -Not -BeNullOrEmpty
        $paramAttrs = @($p.Attributes | Where-Object {
                $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -eq 'Parameter'
            })
        $paramAttrs.Count | Should -Be 1
        @($paramAttrs[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'ValueFromPipeline' -and $_.Argument.Extent.Text -eq '$True' }).Count | Should -Be 1
        @($paramAttrs[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'ValueFromPipelineByPropertyName' -and $_.Argument.Extent.Text -eq '$True' }).Count | Should -Be 1
    }

    It 'restricts OutputFormat to Object and Delimited' {
        $p = $script:ContractParams | Where-Object { $_.Name.VariablePath.UserPath -eq 'OutputFormat' }
        $p | Should -Not -BeNullOrEmpty
        $validate = @($p.Attributes | Where-Object {
                $_ -is [System.Management.Automation.Language.AttributeAst] -and $_.TypeName.Name -eq 'ValidateSet'
            })
        $validate.Count | Should -Be 1
        $validate[0].Extent.Text | Should -Match "'Object'.*'Delimited'"
    }
}
