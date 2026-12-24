# Agent-callable scripts

An agent-callable script is one that an AI agent may run by itself. The `AgentContract` module gives
such a script fixed rules: predictable output, a dry run first, and changes only inside one folder
that an administrator chose. The rules are opt-in. Other scripts in this repository are not affected.

Only an admin script can be agent-callable. Sensors, platform packages and Deploy packages run through
the Tanium Client, most of them on Windows PowerShell 5.1, and keep their own rules in
[STANDARDS.md](../../STANDARDS.md).

The module comes from
[powershell-utilities](https://github.com/jesse-slaton/powershell-utilities/tree/main/Modules/AgentContract).
Its files here, and `Tests/Unit/AgentContract.Tests.ps1`, are exact copies from commit
`7769c26e0f71da2c2489a9eddd42fa3b268c9157`. Fix a fault there first, and then copy the
files again. Only the test fixture differs, because every file here must parse on 5.1.

The module needs PowerShell 7.4 or later, and it works only on Windows, because the allowed folder
comes from a machine-level environment variable.

## Set the allowed root

An administrator sets the folder once, from an elevated session:

```powershell
[Environment]::SetEnvironmentVariable('AGENT_ALLOWED_ROOT', "$env:ProgramData\AgentWork", 'Machine')
```

It must be an existing local folder with no link or junction in its path. Without it only `-Describe`
works. Any other run stops with exit code 78, or with 64 if a parameter value is wrong, because those
are checked first. No parameter and no process variable can replace the folder.

## Run a script

Start the script with `-File`, never with `-Command`, so that exit codes and arguments arrive unchanged:

```powershell
pwsh -NoProfile -NonInteractive -File ./Admin/Demo/New-ProjectFolder.ps1 -Describe
pwsh -NoProfile -NonInteractive -File ./Admin/Demo/New-ProjectFolder.ps1 -Path "$env:ProgramData\AgentWork\demo"
pwsh -NoProfile -NonInteractive -File ./Admin/Demo/New-ProjectFolder.ps1 -Path "$env:ProgramData\AgentWork\demo" -Apply -PlanToken <planToken>
```

1. `-Describe` prints the parameters and exit codes.
2. Without `-Apply` the run is a dry run. It lists the items and returns a `planToken`.
3. `-Apply` with that token makes the changes. If the item list is no longer the same, the token
   does not match and nothing is written. `-PlanToken` without `-Apply` stops with exit code 64.

The same apply command again reports `"changed": false` and exits 0. `-WhatIf` always means a dry
run. The module never asks a question. Where PowerShell would ask one, as with `-Confirm`, the run
stops with exit code 10.

## Output

Success prints one JSON document on stdout and nothing on stderr:

| Field | Meaning |
| --- | --- |
| `operation`, `root` | What the script does, and the allowed root. |
| `mode` | `dry_run` or `apply`. |
| `changed` | Whether this run changed anything. |
| `totalItems`, `maxItems`, `truncated` | The size of the plan, the limit, and whether the list was cut short. |
| `planToken` | The token for `-PlanToken`, or null when the list was cut short. |
| `items` | Each `item` with its `state`: `pending`, `changed` or `unchanged`. |
| `warnings` | Warnings from the script. |

Failure prints nothing on stdout and one JSON line on stderr with `kind`, `message` and `hint`:

| Exit code | Kind | Meaning |
| --- | --- | --- |
| 0 | `ok` | The run finished. The result is on stdout. |
| 10 | `confirmation_required` | Apply needs the plan token of a current dry run, or a confirmation was not given. |
| 64 | `usage` | A parameter value is missing, malformed or out of range. |
| 66 | `not_found` | Something the script needs does not exist. |
| 70 | `internal` | The script failed in an unexpected way. |
| 77 | `refused` | The request breaks a safety rule, such as the allowed root or the item cap. |
| 78 | `config` | The allowed root is not set up correctly on this computer. |

Exit code 1 comes from PowerShell itself, for example for an unknown parameter. Its error text is
not JSON.

## Write a script

This example is `Admin/Demo/New-ProjectFolder.ps1`. The import needs the script two folders below the
repository root. The script makes one call, to
[Invoke-AgentContract](https://jesse-slaton.github.io/powershell-utilities/reference/modules/AgentContract/Invoke-AgentContract/):

```powershell
#Requires -Version 7.4
# agent-callable

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Path,
    [switch]$Apply,
    [string]$PlanToken,
    [switch]$Describe
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../../Modules/AgentContract/AgentContract.psd1') -Verbose:$false 3>$null

$contract = @{
    Cmdlet    = $PSCmdlet
    Operation = 'create project folders'
    MaxItem   = 20
    Parameter = [ordered]@{
        Path = @{ Type = 'path'; Required = $true; Description = 'The project folder to create.' }
    }
    GetItem   = {
        param($Value)
        foreach ($name in 'in', 'out') { @{ Path = Join-Path -Path $Value.Path -ChildPath $name } }
    }
    TestItem  = { param($Item) Test-Path -LiteralPath $Item.Path -PathType Container }
    SetItem   = { param($Item) New-Item -Path $Item.Path -ItemType Directory }
}
Invoke-AgentContract @contract
```

- Keep the `# agent-callable` line. It marks the script, and the pattern gate checks marked scripts.
  The rules, and which of them a person must review, are in
  [STANDARDS.md](../../STANDARDS.md#r-39-agent-callable-scripts) (R-39).
- Add a [replay case](#agent-replay-cases), or CI fails.
- The example leaves out the help. An admin script still needs full help (R-07 and R-29) and follows the
  other rules for admin scripts.
- Keep the `$ErrorActionPreference = 'Stop'` line. Without it, a mistake in the call itself, such as
  a missing `SetItem`, can print an error and still exit 0.
- Print nothing before the call. The module cannot stop output from before it runs, and warnings go
  to stdout too, so end each import with `3>$null`.
- Start native programs with `&`. The module cannot stop the output of `Start-Process -NoNewWindow`,
  which lands on stdout next to the JSON, and PowerShell does not check the exit code of a program
  that `Start-Process` started.
- Do not leave a script block with `exit`, `break` or `continue`; use `return`. The run stops with
  exit code 70. The module cannot stop `[Environment]::Exit()`, which ends the run with no JSON.
- Do not change preference variables in a script block. They are set again before each block, but a
  change can still hide an error in the same block.
- Declare your own parameters as `[string]`, or `[switch]` for a switch, without `Mandatory`, a
  default or a validation attribute. Put the type, range and default in the `Parameter` table, so
  that a bad value gets the JSON error and `-Describe` shows the rule. A `Mandatory` parameter that
  is missing stops the script before the module can check it.
- Leave `ConfirmImpact` out. `High` would ask a question on every apply run, so it is refused.
- `TestItem` runs again after each `SetItem`, and once more for every item at the end. The run stops
  with exit code 70 unless it then returns `$true`, so it must check the same thing that `SetItem`
  changes. Its warnings can be listed more than once.
- `SetItem` must wait until the change is finished, and must accept an item that an earlier one
  already set. Creating the folder `a/b` also creates `a`, for example.
- `GetItem` must list what the result should be, not what is left to do. A list that gets shorter as
  the work is done gives a new token, so the second run stops with exit code 10. A script that
  deletes should therefore list the names it was asked to delete, also when they are already gone.
- Put every value that decides what is written into the item, and name every property that holds a
  path in `PathProperty`. Only those are covered by the token and the path check. Each block gets
  its own copy of the item. The allowed root itself is refused as an item path.
- Use [Exit-AgentContract](https://jesse-slaton.github.io/powershell-utilities/reference/modules/AgentContract/Exit-AgentContract/) to stop with a
  kind of your own, such as `not_found`. Other errors are reported as `internal`, without their text.
- Do not put secrets in items, warnings or messages. They are printed.
- Do not let a parameter set `MaxItem`.

## Agent replay cases

`Tests/AgentReplay.Tests.ps1` replays agent misuse against every script that has the `# agent-callable`
marker. It copies `Admin/` and `Modules/` to a temporary folder and runs the script there with
`pwsh -File`. The allowed root is a new temporary folder for each case. Only the function that reads the
machine variable is replaced in the copy, so no test reads or changes that variable.

Each marked script needs one file, `Tests/AgentReplay/<ScriptName>.psd1`:

```powershell
@{
    Script    = 'Admin/Demo/New-ProjectFolder.ps1'
    Folder    = @('data')
    Text      = @{ 'data/list.txt' = 'one' }
    Argument  = @{ Path = '{root}/data' }
    OtherPlan = @{ Path = '{root}/data/other' }
    NoOverCap = 'The script always plans two items.'
}
```

| Key | Meaning |
| --- | --- |
| `Script` | The path from the repository root. |
| `Folder`, `Text` | Optional. Folders and text files to create in the root before each case. |
| `Argument` | Parameters of a run that has something to change. A value that starts with `{root}` gets the path of the root. For a switch, `$true` gives it and `$false` leaves it out. |
| `OtherPlan` | Changes to `Argument` that give another plan, for the stale token case. |
| `OverCap` | Changes to `Argument` that give more items than `MaxItem`. |
| `NoOverCap` | Use it in place of `OverCap` when no input can do that. The reason why. |

The bad paths and values come from the script's own `-Describe` output, so a new path or whole number
parameter is covered without a change here. A script needs at least one parameter of type `path`. A
parameter that gets a `{root}` value must have that type, or the test fails.

Every root also holds an entry named `link` that points outside, so give the script a folder below the
root, not the root itself. Changes to files, folders, links and their attributes are seen, in the root,
next to it and in the copy of the scripts, but not changes to access rights. Only `Admin/`, `Modules/` and the script's own folder are copied, so a script cannot
load a file from another folder.

The replay runs the real script with the rights of the person who starts it. A script that breaks the
contract can write outside the temporary folder, so read a script before you run its replay. Programs
that the script leaves running are ended after each run. On Linux and macOS that needs Perl, which both
have.

## Paths

A path must be local and absolute. A path with a link or junction in it is refused, and so is one with
a part that ends in a space or a dot, such as `..`. A path outside the root gets the same answer
whether or not it exists, but on Windows a short name such as `PROGRA~1` can be looked up on disk
before that check.

The part of a path that is the allowed root must have the same upper and lower case as the root, also
on Windows, where a folder can be set to hold both `safe` and `SAFE`. Below the root, another case
gives another plan token, and the apply run stops with exit code 10. Pass the path exactly as in the
dry run.

## What this does not protect against

- **An agent that ignores the dry run.** The token shows that the plan is the same as in a dry run.
  It does not show that a person approved it. An agent can pass it on by itself.
- **An elevated agent.** It can change the machine variable, or the script.
- **A path swapped at the last moment.** Each path is checked again right before its change, but
  another process can still replace a folder with a link between that check and the write.
- **Hard links.** A file in the root can share its content with a file elsewhere on the same drive.
- **A failure halfway.** Finished items are not rolled back. The error hint says how many finished.
- **A script that does not keep to its plan.** The module checks the items, not what `SetItem` does.
