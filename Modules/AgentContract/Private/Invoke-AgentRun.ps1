function ConvertTo-AgentItem {
    <#
    .SYNOPSIS
        Checks one planned item and returns a copy with sorted properties and normalized paths.

    .DESCRIPTION
        Only simple values are allowed, so the plan token covers all of the item. Each path
        property must be present and is checked against the allowed root. The root itself is refused.

    .PARAMETER InputObject
        The item that the script's GetItem block returned.

    .PARAMETER PathProperty
        The properties that hold a path.

    .PARAMETER Root
        The normalized allowed root.

    .PARAMETER Number
        The position of the item, for error messages.

    .EXAMPLE
        ConvertTo-AgentItem -InputObject @{ Path = $file } -PathProperty Path -Root $root -Number 1

    .EXAMPLE
        ConvertTo-AgentItem -InputObject $record -PathProperty Path, Destination -Root $root -Number 2

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [AllowNull()]
        [object]$InputObject,

        [Parameter(Mandatory)]
        [string[]]$PathProperty,

        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [int]$Number
    )

    $source = [System.Collections.Generic.SortedDictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($InputObject -is [System.Collections.IDictionary]) {
        # Not .Keys: on a dictionary that has an entry named Keys, that is the entry.
        foreach ($entry in $InputObject.GetEnumerator()) { $source[[string]$entry.Key] = $entry.Value }
    } elseif ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $InputObject.PSObject.Properties) { $source[$property.Name] = $property.Value }
    } else {
        Exit-AgentContract -Kind internal -Message "Item $Number is not a hashtable or custom object." -Hint 'Report this to the script owner.'
    }

    $item = [ordered]@{}
    foreach ($entry in $source.GetEnumerator()) {
        $name = $entry.Key
        $value = $entry.Value
        if ($null -ne $value) {
            $value = $value.PSObject.BaseObject
            if ($value -isnot [string] -and $value -isnot [bool] -and $value -isnot [int] -and $value -isnot [long]) {
                Exit-AgentContract -Kind internal -Message "Item $Number has a $name value that is not a string, whole number or boolean." -Hint 'Report this to the script owner.'
            }
        }
        $item[$name] = $value
    }
    foreach ($name in $PathProperty) {
        if (-not $item.Contains($name)) {
            Exit-AgentContract -Kind internal -Message "Item $Number has no $name value." -Hint 'Report this to the script owner.'
        }
        $item[$name] = Resolve-AgentPath -Path $item[$name] -Root $Root -Label "Item $Number ($name)"
        # The path is the root or below it, so only the root itself can have the same length.
        if ($item[$name].Length -eq $Root.Length) {
            Exit-AgentContract -Kind refused -Message "Item $Number ($name) is the allowed root itself." -Hint "Use a path below $Root."
        }
    }
    [pscustomobject]$item
}

function Get-AgentPlanToken {
    <#
    .SYNOPSIS
        Returns the plan token: a SHA-256 fingerprint of the operation, the root and the items.

    .DESCRIPTION
        The same operation, root and ordered item list always give the same token, and any
        difference gives another one. It holds no secret and proves no approval.

    .PARAMETER Operation
        The operation name.

    .PARAMETER Root
        The normalized allowed root.

    .PARAMETER Item
        The complete list from ConvertTo-AgentItem, in order.

    .EXAMPLE
        Get-AgentPlanToken -Operation 'create folders' -Root $root -Item $items

    .EXAMPLE
        Get-AgentPlanToken -Operation 'create folders' -Root $root -Item @()

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory)]
        [string]$Operation,

        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Item
    )

    $canonical = ConvertTo-AgentJson -InputObject ([ordered]@{ format = 1; operation = $Operation; root = $Root; items = $Item })
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($canonical)
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Test-AgentItem {
    <#
    .SYNOPSIS
        Runs the script's TestItem block on one item and returns its answer.

    .DESCRIPTION
        Stops with the internal kind when the answer is not one boolean.

    .PARAMETER Contract
        The contract hashtable built by Invoke-AgentContract.

    .PARAMETER Item
        The item from ConvertTo-AgentItem.

    .PARAMETER Warning
        The list that collects warnings.

    .EXAMPLE
        Test-AgentItem -Contract $Contract -Item $item -Warning $warnings

    .EXAMPLE
        if (-not (Test-AgentItem -Contract $Contract -Item $item -Warning $warnings)) { 'pending' }

    .NOTES
        Private to the AgentContract module.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)]
        [hashtable]$Contract,

        [Parameter(Mandatory)]
        [pscustomobject]$Item,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$Warning
    )

    $answer = @(Invoke-AgentCallback -ScriptBlock $Contract.TestItem -ArgumentObject $Item -Warning $Warning -Scope $Contract.Cmdlet.SessionState.PSVariable)
    if ($answer.Count -ne 1 -or $answer[0] -isnot [bool]) {
        Exit-AgentContract -Kind internal -Message 'The TestItem block did not return one boolean.' -Hint 'Report this to the script owner.'
    }
    $answer[0]
}

function Invoke-AgentRun {
    <#
    .SYNOPSIS
        Does the whole run of an agent-callable script and returns the exit code and JSON text.

    .DESCRIPTION
        Checks in this order: the script's own table, the parameter values, the allowed root, the
        paths, every item, the item cap, the plan token. Only then are items tested and changed.
        Each changed item is tested again. Prints nothing and asks nothing.

    .PARAMETER Contract
        The contract hashtable built by Invoke-AgentContract.

    .EXAMPLE
        Invoke-AgentRun -Contract $contract

    .EXAMPLE
        $outcome = Invoke-AgentRun -Contract $contract
        $outcome.ExitCode

    .NOTES
        Private to the AgentContract module. Returns ExitCode and Json.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory)]
        [hashtable]$Contract
    )

    $changedCount = 0
    $hasStarted = $false
    try {
        $cmdlet = $Contract.Cmdlet
        $rules = @(Get-AgentParameterRule -Contract $Contract)
        $bound = $cmdlet.MyInvocation.BoundParameters
        if ($bound.ContainsKey('Describe') -and $bound['Describe']) {
            $description = [ordered]@{
                operation  = $Contract.Operation
                maxItems   = $Contract.MaxItem
                parameters = $rules
                exitCodes  = @(Get-AgentExitCode)
            }
            return [pscustomobject]@{ ExitCode = 0; Json = ConvertTo-AgentJson -InputObject $description }
        }

        if ($bound.ContainsKey('PlanToken') -and -not ($bound.ContainsKey('Apply') -and $bound['Apply'])) {
            Exit-AgentContract -Kind usage -Message '-PlanToken was given without -Apply.' -Hint 'Add -Apply to make the changes, or leave out -PlanToken for a dry run.'
        }
        $ownRules = @($rules | Where-Object { $Contract.Parameter.Contains($_.name) })
        $values = [ordered]@{}
        if ($ownRules.Count -gt 0) {
            $values = Get-AgentParameterValue -Rule $ownRules -BoundParameter $bound
        }
        $root = Get-AgentAllowedRoot
        foreach ($rule in $ownRules) {
            if ($rule.type -eq 'path' -and $null -ne $values[$rule.name]) {
                $values[$rule.name] = Resolve-AgentPath -Path $values[$rule.name] -Root $root -Label "-$($rule.name)" -MustExist:$rule.mustExist
            }
        }

        # Read before the first block runs, because the preferences are set for each block.
        $scope = $cmdlet.SessionState.PSVariable
        $isApply = $bound.ContainsKey('Apply') -and [bool]$bound['Apply'] -and -not $scope.GetValue('WhatIfPreference')
        $confirmLevel = [System.Management.Automation.ConfirmImpact]$scope.GetValue('ConfirmPreference')

        $warnings = [System.Collections.Generic.List[string]]::new()
        $number = 0
        $items = @(
            foreach ($raw in @(Invoke-AgentCallback -ScriptBlock $Contract.GetItem -ArgumentObject ([pscustomobject]$values) -Warning $warnings -Scope $scope)) {
                $number++
                ConvertTo-AgentItem -InputObject $raw -PathProperty $Contract.PathProperty -Root $root -Number $number
            }
        )
        $isTruncated = $items.Count -gt $Contract.MaxItem
        if ($isTruncated -and $isApply) {
            Exit-AgentContract -Kind refused -Message "The plan has $($items.Count) items and the limit is $($Contract.MaxItem)." -Hint 'Narrow the request and start again with a dry run.'
        }
        $token = $null
        if ($isTruncated) {
            $warnings.Add("The plan has $($items.Count) items and the limit is $($Contract.MaxItem). Only the first $($Contract.MaxItem) are listed, and there is no plan token.")
        } else {
            $token = Get-AgentPlanToken -Operation $Contract.Operation -Root $root -Item $items
        }
        if ($isApply) {
            $given = [string]$bound['PlanToken']
            if ([string]::IsNullOrWhiteSpace($given)) {
                Exit-AgentContract -Kind confirmation_required -Message 'Apply needs a plan token.' -Hint 'Run without -Apply, review the items, and pass its planToken as -PlanToken.'
            }
            if (-not [string]::Equals($given, $token, [System.StringComparison]::Ordinal)) {
                Exit-AgentContract -Kind confirmation_required -Message 'The plan token does not match the current plan.' -Hint 'The items changed since the dry run. Run without -Apply and review them again.'
            }
        }

        $steps = @(
            foreach ($item in ($items | Select-Object -First $Contract.MaxItem)) {
                $isDone = Test-AgentItem -Contract $Contract -Item $item -Warning $warnings
                [pscustomobject][ordered]@{ state = if ($isDone) { 'unchanged' } else { 'pending' }; item = $item }
            }
        )
        $pending = @($steps | Where-Object { $_.state -eq 'pending' })
        if ($isApply -and $pending.Count -gt 0) {
            # ShouldProcess asks when the script's impact reaches the preference. Nobody may be there
            # to answer, so the run stops instead.
            $impact = [System.Management.Automation.CommandMetadata]::new($cmdlet.MyInvocation.MyCommand).ConfirmImpact
            if ($confirmLevel -ne 'None' -and $impact -ge $confirmLevel) {
                $hint = if ($bound.ContainsKey('Confirm')) { 'Leave out -Confirm. The plan token is the confirmation.' } else { "ConfirmPreference is $confirmLevel. Report this to the script owner." }
                Exit-AgentContract -Kind confirmation_required -Message 'PowerShell would ask for a confirmation, and an agent-callable script never asks.' -Hint $hint
            }
            $scope.Set('ConfirmPreference', 'None')  # a block may have changed it
            # With -Verbose, ShouldProcess writes to the console, which must stay out of stdout.
            if (-not (Invoke-AgentQuietly -QuietBlock { $cmdlet.ShouldProcess("$($pending.Count) item(s) under $root", $Contract.Operation) })) {
                Exit-AgentContract -Kind internal -Message 'ShouldProcess declined the approved plan.' -Hint 'A script block may have turned on WhatIfPreference. Report this to the script owner.'
            }
            foreach ($step in $pending) {
                foreach ($name in $Contract.PathProperty) {
                    $null = Resolve-AgentPath -Path $step.item.$name -Root $root -Label "A planned item ($name)"
                }
                $hasStarted = $true
                $null = Invoke-AgentCallback -ScriptBlock $Contract.SetItem -ArgumentObject $step.item -Warning $warnings -Scope $scope
                if (-not (Test-AgentItem -Contract $Contract -Item $step.item -Warning $warnings)) {
                    Exit-AgentContract -Kind internal -Message 'An item was not as wanted after its change.' -Hint 'Report this to the script owner.'
                }
                $step.state = 'changed'
                $changedCount++
            }
        }
        if ($isApply) {
            # A later item can undo an earlier one, for example when two items have one path.
            foreach ($step in $steps) {
                if (-not (Test-AgentItem -Contract $Contract -Item $step.item -Warning $warnings)) {
                    Exit-AgentContract -Kind internal -Message 'An item was not as wanted at the end of the run.' -Hint 'Two items may work against each other. Report this to the script owner.'
                }
            }
        }

        $result = [ordered]@{
            operation  = $Contract.Operation
            mode       = if ($isApply) { 'apply' } else { 'dry_run' }
            changed    = $changedCount -gt 0
            root       = $root
            totalItems = $items.Count
            maxItems   = $Contract.MaxItem
            truncated  = $isTruncated
            planToken  = $token
            items      = $steps
            warnings   = @($warnings)
        }
        [pscustomobject]@{ ExitCode = 0; Json = ConvertTo-AgentJson -InputObject $result }
    } catch {
        ConvertTo-AgentFailure -ErrorRecord $_ -ChangedCount $changedCount -HasStarted:$hasStarted
    }
}
