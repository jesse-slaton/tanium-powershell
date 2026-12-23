function Get-AgentParameterRule {
    <#
    .SYNOPSIS
        Checks the script's parameter table against its param block and returns the full table.

    .DESCRIPTION
        Adds the parameters every agent-callable script has. A mistake in the script, such as a
        parameter with no entry, a misspelled rule or a type that PowerShell would check itself,
        stops with the internal kind on every run, so it cannot silently turn a check off.

    .PARAMETER Contract
        The contract hashtable built by Invoke-AgentContract.

    .EXAMPLE
        Get-AgentParameterRule -Contract $contract

    .EXAMPLE
        $rules = Get-AgentParameterRule -Contract $contract

    .NOTES
        Private to the AgentContract module. Returns one object per parameter.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory)]
        [hashtable]$Contract
    )

    $common = [ordered]@{
        Apply     = @{ Type = 'switch'; Description = 'Make the changes. Needs -PlanToken. Without it the run is a dry run.' }
        PlanToken = @{ Type = 'string'; Description = 'The planToken value of the dry run to apply. Needs -Apply.' }
        Describe  = @{ Type = 'switch'; Description = 'Print the parameters and exit codes, and do nothing else.' }
        WhatIf    = @{ Type = 'switch'; Description = 'Force a dry run, even with -Apply.' }
    }
    $problem = [System.Collections.Generic.List[string]]::new()
    $command = $Contract.Cmdlet.MyInvocation.MyCommand
    if ($command -isnot [System.Management.Automation.ExternalScriptInfo]) {
        Exit-AgentContract -Kind internal -Message 'Invoke-AgentContract was not called from a script file.' -Hint 'Report this to the script owner.'
    }
    if ([System.Management.Automation.CommandMetadata]::new($command).ConfirmImpact -eq 'High') { $problem.Add('ConfirmImpact is High, so every apply run would ask a question') }
    if ($Contract.MaxItem -lt 1) { $problem.Add('MaxItem is less than 1') }
    if (@($Contract.PathProperty).Count -eq 0) { $problem.Add('PathProperty is empty') }
    # Not .Keys: with a parameter named Keys, that is its entry.
    $ownNames = @(foreach ($entry in $Contract.Parameter.GetEnumerator()) { $entry.Key })
    $names = $ownNames + @($common.Keys)
    foreach ($name in $names) {
        $declared = $command.Parameters[$name]
        if (-not $declared) {
            $problem.Add("the script does not declare -$name")
            continue
        }
        $rule = if ($common.Contains($name)) { $common[$name] } else { $Contract.Parameter[$name] }
        $type = if ($rule -is [System.Collections.IDictionary] -and $rule['Type'] -eq 'switch') { [switch] } else { [string] }
        if ($declared.ParameterType -ne $type) { $problem.Add("-$name is not declared as [$($type.Name -replace 'Parameter$')]") }
        foreach ($attribute in $declared.Attributes) {
            if ($attribute -is [System.Management.Automation.ValidateArgumentsAttribute]) { $problem.Add("-$name has a validation attribute") }
            if ($attribute -is [System.Management.Automation.ParameterAttribute] -and $attribute.Mandatory) { $problem.Add("-$name is Mandatory") }
        }
    }
    $builtIn = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
    foreach ($entry in $command.Parameters.GetEnumerator()) {
        $name = $entry.Key
        if ($name -notin $names -and $name -notin $builtIn) { $problem.Add("-$name has no entry in the parameter table") }
    }
    foreach ($declared in $command.ScriptBlock.Ast.ParamBlock.Parameters) {
        if ($declared.DefaultValue) { $problem.Add("-$($declared.Name.VariablePath.UserPath) has a default in the param block, not in the table") }
    }
    foreach ($name in $ownNames) {
        $rule = $Contract.Parameter[$name]
        if ($rule -isnot [System.Collections.IDictionary]) {
            $problem.Add("the entry for -$name is not a hashtable")
            continue
        }
        if ($common.Contains($name)) { $problem.Add("-$name is reserved") }
        if ($rule['Type'] -notin 'path', 'string', 'int', 'switch') { $problem.Add("-$name has an unknown Type") }
        if ([string]::IsNullOrWhiteSpace($rule['Description'])) { $problem.Add("-$name has no Description") }
        foreach ($key in @(foreach ($entry in $rule.GetEnumerator()) { $entry.Key })) {
            $usedBy = switch ($key) {
                'Minimum' { 'int' }
                'Maximum' { 'int' }
                'MustExist' { 'path' }
                'Default' { 'path', 'string', 'int' }
                'Required' { 'path', 'string', 'int' }
                'Type' { $rule['Type'] }
                'Description' { $rule['Type'] }
                default { @() }
            }
            if ($rule['Type'] -notin @($usedBy)) { $problem.Add("-$name has a rule that does not apply, '$key'") }
        }
        $default = $rule['Default']
        if ($rule['Type'] -eq 'int' -and $null -ne $default) {
            if ($default -isnot [int] -and $default -isnot [long]) {
                $problem.Add("the Default of -$name is not a whole number")
            } elseif (($null -ne $rule['Minimum'] -and $default -lt $rule['Minimum']) -or ($null -ne $rule['Maximum'] -and $default -gt $rule['Maximum'])) {
                $problem.Add("the Default of -$name is out of range")
            }
        }
    }
    if ($problem.Count -gt 0) {
        Exit-AgentContract -Kind internal -Message "The script does not follow the agent contract: $($problem -join '; ')." -Hint 'Report this to the script owner.'
    }

    foreach ($table in $Contract.Parameter, $common) {
        foreach ($entry in $table.GetEnumerator()) {
            $name = $entry.Key
            $rule = $entry.Value
            [pscustomobject][ordered]@{
                name        = $name
                type        = $rule['Type']
                required    = [bool]$rule['Required']
                default     = $rule['Default']
                minimum     = $rule['Minimum']
                maximum     = $rule['Maximum']
                mustExist   = [bool]$rule['MustExist']
                description = $rule['Description']
            }
        }
    }
}

function Get-AgentParameterValue {
    <#
    .SYNOPSIS
        Checks the values the script was started with and returns them, converted to their types.

    .DESCRIPTION
        Stops with the usage kind when a required value is missing, a value is blank, or a number
        is malformed or out of range. The bad value is not printed. Paths are checked later.

    .PARAMETER Rule
        The rules from Get-AgentParameterRule.

    .PARAMETER BoundParameter
        The parameters the script was started with.

    .EXAMPLE
        Get-AgentParameterValue -Rule $rules -BoundParameter $Cmdlet.MyInvocation.BoundParameters

    .EXAMPLE
        $values = Get-AgentParameterValue -Rule $rules -BoundParameter $bound

    .NOTES
        Private to the AgentContract module. Returns an ordered dictionary.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param (
        [Parameter(Mandatory)]
        [object[]]$Rule,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary]$BoundParameter
    )

    $hint = 'Run the script with -Describe to see its parameters.'
    $values = [ordered]@{}
    foreach ($entry in $Rule) {
        $name = $entry.name
        if ($entry.type -eq 'switch') {
            $values[$name] = $BoundParameter.ContainsKey($name) -and [bool]$BoundParameter[$name]
            continue
        }
        if (-not $BoundParameter.ContainsKey($name)) {
            if ($entry.required) {
                Exit-AgentContract -Kind usage -Message "-$name is required." -Hint $hint
            }
            $values[$name] = $entry.default
            continue
        }
        $text = [string]$BoundParameter[$name]
        if ([string]::IsNullOrWhiteSpace($text)) {
            Exit-AgentContract -Kind usage -Message "-$name is blank." -Hint $hint
        }
        if ($entry.type -ne 'int') {
            $values[$name] = $text
            continue
        }
        $number = 0L
        if (-not [long]::TryParse($text, [System.Globalization.NumberStyles]::AllowLeadingSign, [cultureinfo]::InvariantCulture, [ref]$number)) {
            Exit-AgentContract -Kind usage -Message "-$name is not a whole number." -Hint $hint
        }
        if ($null -ne $entry.minimum -and $number -lt $entry.minimum) {
            Exit-AgentContract -Kind usage -Message "-$name is less than $($entry.minimum)." -Hint $hint
        }
        if ($null -ne $entry.maximum -and $number -gt $entry.maximum) {
            Exit-AgentContract -Kind usage -Message "-$name is more than $($entry.maximum)." -Hint $hint
        }
        $values[$name] = $number
    }
    $values
}
