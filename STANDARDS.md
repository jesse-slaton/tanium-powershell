# PowerShell coding standard

This file is the coding standard for every PowerShell file in this repository
(`.ps1`, `.psm1`, `.psd1`). It applies to new and changed code. Untouched legacy
files are tracked in a baseline (rule R-31) and are brought into line when a PR
edits them.

Contents: [Scope](#scope) | [Script categories](#script-categories) | [About the checks](#about-the-checks) | [Cross-cutting rules](#cross-cutting-rules) | [Execution context](#execution-context) | [Sensors](#sensors) | [Platform packages](#platform-packages) | [Deploy packages](#deploy-packages) | [Admin and API scripts](#admin-and-api-scripts) | [Package and sensor combo](#package-and-sensor-combo) | [Enforcement](#enforcement)

## Scope

The standard covers the four script categories in this repository:

- `Sensors/` (and its subfolders): read-only data collection.
- `Packages/<area>/`: state-changing platform packages.
- `Deploy-Packages/`: software install, update, and remove through Tanium Deploy.
- `Admin/`: admin and API scripts run from an admin workstation.

It also covers shared code under `Modules/` and the copy-paste helpers under
`Packages/Templates/`, where the rules apply to a file's role. This repository has
no `Scripts/` directory.

Rules apply to new and modified files. Legacy scripts
are not proof of compliance, and a file only has to satisfy every rule once a PR
edits it (rule R-31). `Tests/**` is exempt from rule R-01 (Pester needs
`<Name>.Tests.ps1`) and from the header part of rule R-07, because Pester files and
fixtures are not scripts a user runs.

Rule keywords follow RFC 2119. **MUST** is a hard requirement, **SHOULD** is the
expected default with exceptions that need a reason, and **MAY** is optional.

## Script categories

Classify a script before applying its rules:

| Category | Purpose | Runs | Changes state? | Help | Directory |
| --- | --- | --- | --- | --- | --- |
| Sensor | Read endpoint state, return it | On the endpoint, under Tanium | Never (read-only) | Short help header (R-07) | `Sensors/` |
| Platform package | Change endpoint state (config, registry, services) | On the endpoint, under Tanium | Yes | Short help header (R-07) | `Packages/<area>/` |
| Deploy package | Install, update, or remove software | On the endpoint, through Tanium Deploy | Yes | Short help header (R-07) | `Deploy-Packages/` |
| Admin/API script | Manage the Tanium Client or call the Tanium API | Admin workstation, outside Tanium | Yes | Full comment-based help (Get-Help) | `Admin/` |

Selection rules:

- If the script only reads endpoint state, it is a sensor.
- If the script changes endpoint state directly, it is a platform package.
- If the script installs, updates, or removes software through Tanium Deploy, it is
  a deploy package.
- If the script runs outside Tanium or manages the Tanium Client itself, it is an
  admin/API script.
- If a read operation exceeds the sensor runtime limit, use the package and sensor
  combo pattern (rule R-30).

A `-Package.ps1` suffix does not prove a file executes an action. Files under
`Packages/` and `Admin/` that only define functions must say so in their header
(rule R-07).

## About the checks

Each rule below ends with a **Checked by** line. The automated checks are delivered
as the M3 parts of issue #43. A rule that no part automates is **Checked by review**,
which means a reviewer applies it by hand until a check lands.

| Part | What it checks |
| --- | --- |
| #44 | Baseline mechanism, the analyzer settings file, and layout rules: indentation, whitespace, braces, trailing whitespace, line endings, and approved verbs. |
| #45 | Output streams, aliases, positional parameters, error handling (empty catch), and the header rule (help block presence). |
| #46 | Tanium AST checks: sensor read-only and no prompts, platform package `SupportsShouldProcess`, no `Invoke-Expression`, and the Sysnative relaunch exception. |
| #47 | File names, strict mode, and casing. |
| #48 | Comment-based help grading (fail below Complete). |

## Cross-cutting rules

### R-01 File names

Rule: name each script `Verb-Noun.ps1`. The verb is an approved verb, the noun is a
singular PascalCase noun. `-Sensor` and `-Package` are the only allowed suffixes after
the noun. No spaces, no underscores.

```powershell
Get-InstalledSoftware-Package.ps1     # good: package suffix
Get-AttachedMonitorInfo-Sensor.ps1    # good: sensor suffix
get_installed_softwares.ps1           # bad: underscores, lower case, plural noun
Fetch-Data.ps1                        # bad: Fetch is not an approved verb
```

Why: `Verb-Noun` names sort and tab-complete predictably, and they match the function
inside. The suffix tells a reader, and the Tanium convention, which category a file
belongs to.

Checked by #47. Existing files with names that would break a deployed Tanium name
are baselined, not renamed (rule R-31).

### R-02 Indentation

Rule: 4 spaces per level, no tabs. A pipeline continuation line is indented one
extra level.

```powershell
Get-CimInstance -ClassName Win32_Service |
    Where-Object { $_.State -eq 'Running' } |
    Select-Object -Property Name, StartMode
```

Checked by #44 (`PSUseConsistentIndentation`), which also adds the `.editorconfig`
that sets the same width in editors.

### R-03 Output streams

Rule: `Write-Host` is banned, except in interactive TUI or menu scripts under
`Admin/` (rule R-28).

- Data goes to the pipeline (implicit output or `Write-Output`).
- Diagnostics go to `Write-Verbose`.
- Problems go to `Write-Warning` or `Write-Error`.
- Long runs report with `Write-Progress`.

Sensors never use `Write-Host`, even though they are not interactive (rule R-19).

Checked by #45 (`PSAvoidUsingWriteHost`, with the interactive admin exception).
Sensors are additionally checked by #46, which has no `Write-Host` exception.

### R-04 Legacy APIs

Rule: these are banned. Each check message names the replacement.

| Banned | Use instead |
| --- | --- |
| `Get-WmiObject`, `Remove-WmiObject`, `Set-WmiInstance`, `Invoke-WmiMethod`, `Register-WmiEvent`, `[wmi]`, `[wmiclass]`, `[wmisearcher]` | `Get-CimInstance`, `Set-CimInstance`, `New-CimInstance`, `Remove-CimInstance`, `Invoke-CimMethod`, `Register-CimIndicationEvent` |
| `Net.WebClient`, `HttpWebRequest` | `Invoke-RestMethod`, `Invoke-WebRequest` |
| `New-Object PSObject` followed by `Add-Member` | `[pscustomobject]@{ ... }` |
| `wmic`, `reg.exe`, `net.exe` where a cmdlet exists | the matching cmdlet |
| `Invoke-Expression` | a direct call, `&`, or a parameter |
| `[Reflection.Assembly]::LoadWithPartialName` | `Add-Type -AssemblyName` |

Sensors SHOULD prefer CIM over WMI (CIM works in both Windows PowerShell 5.1 and
PowerShell 7, and is faster for the read-only queries sensors make).

Checked by #46 (`Invoke-Expression`); the remaining replacements are checked by
review.

### R-05 Aliases and positional parameters

Rule: no aliases in committed code. Write `Where-Object`, not `?` or `where`;
`ForEach-Object`, not `%`; `Get-ChildItem`, not `ls` or `dir`. A positional
parameter is allowed only for the obvious first parameter; name every other one.

Checked by #45 (`PSAvoidUsingCmdletAliases`, `PSAvoidUsingPositionalParameters`).

### R-06 Errors

Rule:

- Where a failure matters, use `-ErrorAction Stop` inside `try`/`catch`.
- A failure on one item writes `Write-Error -ErrorAction Continue` and the loop
  continues. A failure of the whole run throws or exits non-zero.
- No empty `catch` blocks.
- Setting `SilentlyContinue` or `Ignore` by any route needs an explanatory comment
  on the same line or the line directly above.
- Sensor and Deploy-package scripts end with an explicit top-level `exit` code
  (rules R-21 and R-27).

Checked by #45 (`PSAvoidUsingEmptyCatchBlock`); the `SilentlyContinue` comment rule
and the top-level `exit` rule are checked by review.

### R-07 Header and comment-based help

Rule: every script starts with a comment-based help block, which is the script's
header. There is no separate `# Author` / `# Created` / `# Modified` comment block,
because a separate header duplicated and conflicted with comment-based help.
Provenance is recorded by git history rather than hand-maintained date lines, and
imported scripts credit their upstream source in `.NOTES`.

```powershell
<#
.SYNOPSIS
    One-line description.

.DESCRIPTION
    Detailed description.

.PARAMETER Name
    Description of the parameter.

.EXAMPLE
    .\Script-Name.ps1 -Name Value

.NOTES
    Prerequisites:
    - List requirements
#>
```

How much help a script carries depends on its category:

- **Sensors, platform packages, and deploy packages** (endpoint scripts) carry a
  short header: `.SYNOPSIS` and `.NOTES` are required; `.NOTES` holds the
  prerequisites, the Tanium specifications, and for a sensor its error row (R-21).
  `.DESCRIPTION`, `.PARAMETER`, and `.EXAMPLE` are optional; add one only when the
  synopsis cannot carry what an operator needs. Keep inline comments to the ones
  that explain why (for example the comment R-06 requires); do not narrate the
  code.
- **Admin and API scripts** carry full help that `Get-Help` shows, with at least two
  examples (rule R-29).

Why: endpoint scripts are ephemeral. Tanium copies them to every endpoint, runs them
non-interactively, and nobody reads them with `Get-Help` there. Every byte of help
travels to every endpoint on every run, and a sensor script has a size budget
(R-34). The full help lives in the admin scripts, which people do run at a shell.

Checked by #45 (help block presence) and #48 (by category: endpoint scripts need
`.SYNOPSIS` and `.NOTES`; admin and API scripts need Complete).

### R-08 Strict mode

Rule: call `Set-StrictMode -Version 3.0` at the top level of every module `.psm1`
and every new or ported script. Pin `3.0`; do not use `-Version Latest`. Existing
scripts adopt it when a PR edits them.

Checked by #47.

### R-09 Braces and whitespace

Rule: one true brace style (OTBS): the opening brace stays on the line of the
statement, and `else`, `elseif`, `catch`, and `finally` go on the line of the
closing brace. Put spaces around operators and after commas. No trailing
whitespace. At most one blank line in a row.

Checked by #44 (`PSPlaceOpenBrace`, `PSPlaceCloseBrace`, `PSUseConsistentWhitespace`,
`PSAvoidTrailingWhitespace`).

### R-10 Casing

Rule:

- PascalCase: functions, parameters, script-scope and module-scope variables, public
  properties.
- camelCase: local variables.
- Lower-case keywords (`if`, `foreach`, `function`, `param`).
- Canonical casing for cmdlet names (`Get-ChildItem`, not `get-childitem`).

Checked by #47 (`PSUseCorrectCasing`, plus keyword and parameter casing checks).

### R-11 Encoding and line endings

Rule:

- ASCII preferred. If a file needs a non-ASCII character, save it as UTF-8 with BOM.
  Never UTF-16.
- LF line endings in the repository. The `.gitattributes` that sets `text eol=lf`
  for `*.ps1`, `*.psm1` and `*.psd1` is added by #44; until then this part is
  checked by review.
- Every file ends with a final newline.

Checked by #44 once it adds `.gitattributes` and the line-ending check; the BOM and
UTF-16 rules are checked by review.

### R-12 Branching (switch vs if)

Rule: an `if`/`elseif` chain that compares ONE variable to 3 or more constants with
`-eq` must be a `switch`. Every `switch` has a `default` clause. In a `switch` whose
cases can overlap (`-Regex`, `-Wildcard`, or a script-block condition), every
non-default case ends with `break` or `continue`. Duplicate constant labels are an
error.

Checked by review.

## Execution context

These rules capture what is known about how Tanium runs a script. Where a behavior
is not yet confirmed, the rule says so and takes the conservative position.

### R-13 Runtime version

Rule: anything that runs on an endpoint (sensors, platform packages, deploy
packages) MUST stay compatible with Windows PowerShell 5.1. Use `#Requires -Version
5.1` and avoid cmdlets and syntax that only exist in PowerShell 7.

Supported Windows versions: endpoint code targets Windows 10 and later on clients,
including LTSC releases and devices enrolled in Extended Security Updates (ESU), and
Windows Server 2012 R2 and later on servers, including servers past Microsoft's end
of support, with Windows Management Framework 5.1 installed where the OS predates
it. In these standards, **in-box** means shipped with Windows or with Windows
PowerShell 5.1 and present by default on every one of those versions.

Checked by review (`#Requires -Version 5.1` presence is part of the header check
in #45).

### R-14 Runtime bitness

Rule: the Tanium Client routes package actions through a 32-bit process by default.
A script that must reach a 64-bit location uses `Sysnative` for file paths or
`RegistryView.Registry64` for the registry, rather than assuming a 64-bit process.
The documented `Sysnative` relaunch pattern is the only allowed `powershell.exe`
relaunch.

Checked by #46 (no `powershell.exe` relaunch except the documented `Sysnative`
pattern); the `RegistryView.Registry64` rule is checked by review.

### R-15 Host

Rule: packages run under Tanium's own PowerShell host (`TPowershell.exe`), which may
restrict `Import-Module`. The exact behavior (module import, dot-sourcing payload
files, language mode, execution policy) is recorded once #69 runs, which is
deferred. Until then, the conservative rule is: packages MUST NOT rely on
`Import-Module`. Shared code is inlined into the script or dot-sourced from the
payload, and stays Constrained Language Mode-safe. This bars importing shared code
as a module. A package MAY call commands from the modules R-32 allows for packages,
which autoload; if #69 finds autoloading restricted under `TPowershell.exe`, R-32's
package column is revisited.

Checked by review (deferred to #69).

### R-16 Shared code in sensors

Rule: a sensor's script body is stored in the Tanium console and sent to endpoints
as text. It has no payload of its own, so it cannot dot-source a file shipped beside
it. A sensor MUST NOT depend on any module or script file beyond what R-32 allows
for sensors: in-box modules, and Windows feature modules with the handling R-32
requires. That covers `Import-Module`, `#Requires -Modules`, `using module`,
autoloading from `$env:PSModulePath`, and dot-sourcing a file a platform package
installed: nothing guarantees the module or file is present, or the right version,
on every endpoint the sensor reaches.

Shared code reaches a sensor only by being inlined into the sensor body: by hand
today, and by the build step (issue #68) once it lands, which pastes the shared file
between `# region shared-<name> <version> <sha256>` markers and fails CI on a stale
copy. A fix means updating every sensor that carries it in the console.

Keep shared code in sensors to small, stable, read-only helpers. Sensors do not log.

Code from powershell-utilities is held to a stricter rule than R-15 and this one,
decided in #55, and it covers packages (R-15) as well as sensors. Endpoint code never
imports a powershell-utilities module, even one already on the endpoint. It inlines
the function it calls and every private helper that function reaches, with the code
unchanged (help may be shortened), and its `.NOTES` names each source file:
`Imported from jesse-slaton/powershell-utilities at <full 40-character sha>, from <file>[, <file>].`
For sensors this is permanent (above). For packages, reopen it only when #69
confirms module import under `TPowershell.exe` and a signed, versioned module install
package exists.
Why: nothing delivers modules to endpoints, so an import would fail there; a pinned
copy keeps the code 5.1-compatible and testable here while powershell-utilities
moves to PowerShell 7 only. The cost is that a later fix there does not reach
endpoints until it is ported by hand. The full analysis (options, deploy-by-path,
versioning, 5.1 compatibility) is the decision comment on #55:
<https://github.com/jesse-slaton/tanium-powershell/issues/55#issuecomment-7296510543>

Checked by review (the #68 build step and CI stale-copy failure are not yet landed).
Reviewers check that each inlined copy from powershell-utilities carries the
provenance line, and that no sensor depends on a module or file R-32 does not allow.

### R-32 Module dependencies

Rule: which modules a script may depend on is set by where the module comes from and
by the kind of script. "Depend on" covers every route R-16 lists, including a plain
call to a command that autoloads its module. This rule also covers admin/API
scripts, which do not run under Tanium, so every category is set in one place.

| Module source | Examples | Sensors | Packages (platform and deploy) | Admin/API scripts |
| --- | --- | --- | --- | --- |
| In-box (R-13) | `Microsoft.PowerShell.*`, `CimCmdlets`, `Storage`, `NetAdapter` | allowed | allowed | allowed |
| A Windows feature or role | `BitLocker`, `Hyper-V` | allowed, handled | allowed, handled | allowed, handled |
| Remote Server Administration Tools (RSAT) | `ActiveDirectory`, `GroupPolicy` | forbidden | forbidden | allowed, with a dependency note |
| PowerShell Gallery or any other download | `Az`, `Microsoft.Graph` | forbidden | forbidden | allowed, with a dependency note |

Shared code from this repository or powershell-utilities is not a module dependency:
it is inlined into a sensor (R-16), and inlined into or dot-sourced from a package's
payload (R-15), except that code from powershell-utilities is always inlined (R-16).

**Handled** means the script checks that the module or command is available before
it uses it (for example `Get-Command -Name Get-BitLockerVolume -ErrorAction
SilentlyContinue`, with the comment R-06 requires), and takes a defined path when it
is not. A missing-command error is never the handling. The check runs in the process
Tanium uses (R-14), so a module that exists only for 64-bit PowerShell needs the
R-14 handling; an allowed module is still bound by R-18.

- A sensor returns `N/A`: as the whole result for a single-column sensor, or as one
  row with `N/A` in every column, keeping the column count (R-20). `N/A` means there
  is nothing to report on this endpoint and exits 0; it is distinct from the R-21
  error row, which means the sensor failed.
- A platform package writes a log line naming the missing feature (R-24) and exits
  non-zero with a code documented in its header. A deploy package exits with a
  failure code that R-27 does not treat as success. Neither ends on an unhandled
  error.
- An admin/API script stops with an error that names the missing feature and how to
  enable it (R-28).

A **dependency note** is an entry under `Prerequisites:` in the script's `.NOTES`
(R-07) that names each module and where it comes from (the RSAT capability or
feature name, or the PowerShell Gallery). It SHOULD give the version tested, and the
script SHOULD declare the module with `#Requires -Modules` unless it installs or
loads the module itself.

Checked by review.

## Sensors

### R-17 Read-only

Rule: a sensor MUST be read-only. It MUST NOT write files, registry values, or
logs, and MUST NOT call any state-changing command.

Checked by #46 (an allowlist of read verbs, with named exceptions).

### R-18 Runtime

Rule: a sensor MUST finish in under 1000 ms on target endpoints. This is a
repository requirement for all sensors in this repo, regardless of the Tanium
console's configurable runtime indicators.

Tanium also enforces a hard ceiling: a sensor MUST finish within 15 seconds in
its worst case. Tanium kills a sensor that runs longer, the endpoint returns no
data, and repeated slow runs get the sensor quarantined on that endpoint. Every
bounded call in a sensor adds up to its stated worst case, so the sensor's
`.NOTES` records the worst-case runtime and what bounds it.

Checked by review (runtime is measured, not parsed).

### R-19 No prompts

Rule: a sensor MUST NOT prompt. No `Read-Host`, no `Start-Sleep`, no `Write-Host`,
and no interactive UI.

Checked by #46 (no `Write-Host`, `Read-Host`, or `Start-Sleep`).

### R-20 Output shape

Rule: a sensor returns one row per line. For multiple values, columns are
pipe-delimited with a fixed column count that matches the sensor definition in
Tanium. For a single value, the sensor returns a simple string. Do not join all
rows into one string.

```powershell
Write-Output 'ComputerModel|Version|Build'   # one row, three columns
Write-Output 'Microsoft Windows 11 Pro'      # single value, simple string
```

Return only what the question needs: no timestamps or verbose text unless the
question asks for them (R-33). Tanium sends every row from every endpoint over
the network, so each row costs bandwidth on every run.

Checked by #46 (output only through the success stream); the fixed column count and
delimiter are checked by review against the sensor definition.

### R-21 Error row and exit codes

Rule: a sensor that fails returns a defined error row as its result, never an empty
result. The error row is documented in the sensor's help block. A sensor ends with
a defined exit code (0 for a result or a handled error row, non-zero only when the
sensor itself cannot run).

Checked by review.

### R-33 Unique strings

Rule: a sensor's answers MUST come from a small, stable set of values. Do not return
values that change on every run or differ on every endpoint unless that value is the
point of the sensor:

- no current time, and no timestamp finer than the question needs (round to the day,
  or return an age bucket such as `0-7 days`);
- no GUIDs, random values, process IDs, session IDs, or temp file names;
- no free-text exception messages; return the defined error row (R-21) instead;
- no exact counters or sizes when a range answers the question (`1-10 GB`, not
  `7,341,229,056`).

When a sensor must return high-cardinality values (file hashes, paths, user names),
its `.NOTES` says so and records the Max String Age to set on the sensor definition
(Tanium's best practice is 7 days; custom sensors have it off by default).

Why: Tanium stores every distinct answer string and keeps it in memory. Many unique,
single-use strings grow that cache until questions show `[results currently
unavailable]`. Source: [Manage sensor string growth](https://docs.tanium.com/en/user-guides/core-platform/tanium-console/cloud/reference-manage-sensor-string-growth).

Checked by review.

### R-34 Output and script size

Rule: a sensor SHOULD return at most 1000 rows on a target endpoint (Tanium's
best-practice ceiling); filter or parameterize a sensor that would return more. The
client also enforces hard limits, `SensorMaxResultSize` (10,485,760 bytes by
default) and `SensorMaxResultRowCount` (100,000 rows by default, Tanium Client 7.6.2
and later); a result over either is cut off.

Keep the sensor script itself small. Tanium does not publish a maximum script size
that this repository could find, so treat size as a budget: a sensor carries only
the helpers it calls, and its help follows the short header in R-07. When a limit is
found, record it here with its source.

Sources: [Tanium Server and Client 7.6.2.1204 release notes](https://kb.tanium.com/Release_Notes_Tanium_Server_and_Tanium_Client_(Version_7.6.2.1204))
and [Sensor creation](https://kb.tanium.com/Sensor_Creation_6.2).

Checked by review.

### R-35 No network calls

Rule: a sensor MUST NOT make a network call of any kind: no HTTP, FTP, ping,
traceroute, or DNS lookups, and no Active Directory or LDAP queries. Code can
reach the network under some conditions without looking like it does, so a
sensor also avoids local services that can be slow to answer, or bounds the
call with a timeout (as #153 does with `-OperationTimeoutSec`).

Source: Tanium sensor best practices (linked in #162).

Checked by review. Automatable checks (the network cmdlets `Invoke-WebRequest`,
`Invoke-RestMethod`, `Test-Connection`, `Resolve-DnsName`, `[System.Net.*]`,
`ADSI`, and `Get-AD*` in a sensor) are requested under #46.

### R-36 No remote file systems

Rule: a sensor MUST NOT read a remote path: no UNC paths
(`\\example.invalid\share`, a reserved host), no
mapped network drives, and no symbolic links or junctions that resolve to
either. That includes paths a sensor gets indirectly:

- PATH scans, where `$env:Path` can hold UNC entries;
- paths taken from parameters, for parameterized sensors.

Check that a path is local before touching it (`[System.IO.Path]::IsPathRooted`
and not starting with `\\`, plus a fixed-drive check where relevant), and skip
anything else without touching it.

Source: Tanium sensor best practices (linked in #162).

Checked by review. An automatable check (a UNC path literal in a sensor) is
requested under #46; paths from parameters stay checked by review.

### R-37 Console naming

Rule: name the sensor in the Tanium console `<Customer>-<WhatItDoes>`, with the
customer prefix `JS-` for this repository, so custom content is told apart from
Tanium's own. The file name follows R-01; the console name follows this rule.

Checked by review.

### R-38 Sensor languages

Rule: on Windows, sensors in practice are VBScript, WQL, PowerShell, or Python
(BES Relevance exists but is not used here). Every language follows R-17 to
R-21 and R-35 to R-37. VBScript uses `Option Explicit`. Language-specific lint
is added when the first sensor in that language lands.

Checked by review.

## Platform packages

### R-22 Idempotent

Rule: a platform package MUST be idempotent. It MUST check the current state before
it makes a change, and running it twice must produce the same result as running it
once.

Checked by review.

### R-23 SupportsShouldProcess

Rule: a state-changing platform package MUST declare
`[CmdletBinding(SupportsShouldProcess)]` and wrap each change in
`$PSCmdlet.ShouldProcess` (issue #4), so `-WhatIf` and `-Confirm` work. This rule
does not apply to deploy packages (rule R-26).

Checked by #46.

### R-24 Logging location

Rule: a platform package MUST NOT default its log to the current working directory, which
is not stable under Tanium. When a package writes a log or an output file, it picks the
folder in this order:

1. the package's own parameter (for example `-LogPath` or `-OutputPath`);
2. else the machine environment variable `SUPPORT_LOGS_PATH` for logs, or
   `SUPPORT_PATH` for other output, read with
   `[Environment]::GetEnvironmentVariable(name, 'Machine')`;
3. else the user's `%TEMP%`, or the machine `TEMP`
   (`[Environment]::GetEnvironmentVariable('TEMP', 'Machine')`) when the script runs
   as SYSTEM, detected with `[Security.Principal.WindowsIdentity]::GetCurrent().IsSystem`.

Read the variables from the machine scope, not `$env:`: the Tanium client service keeps
the environment it started with, so `$env:` does not see a variable set after that
service started. The contract is the one in jesse-slaton/powershell-utilities#300.
The lookup is inlined in each package (R-15, R-16) so the package stays self-contained
and Windows PowerShell 5.1 compatible; #68 can replace the hand copy with the pasted
shared file once that build step lands. The script header names the parameter, the
variable, and the artifact it writes. A package that writes no log needs no log
parameter. A persistent install location (software the package installs and that must
survive) MAY keep a documented default instead, with a parameter to change it.

Checked by review.

### R-25 Rate limiting

Rule: a platform package that does expensive work (large downloads, disk scans,
network traffic, or runs longer than about 30 seconds) SHOULD rate-limit itself so
it does not hammer an endpoint on every action (issue #12). Use the registry
rate-limiting pattern from `Packages/Templates/RateLimiting-Helpers.ps1`, copying
the helpers into the package. This pattern does not apply to deploy packages, which
use Tanium Deploy's own controls.

Checked by review.

## Deploy packages

### R-26 Install, update, remove

Rule: a deploy package handles the software lifecycle: install, update, and remove.
It SHOULD be idempotent. It MUST NOT declare `SupportsShouldProcess` or rely on
`-WhatIf`: Tanium Deploy owns the preview, so a deploy package is exempt from rule
R-23.

Checked by review (#46 exempts deploy packages from the `SupportsShouldProcess`
check).

### R-27 Exit codes

Rule: a deploy package MUST return the exit codes Tanium Deploy treats as success,
and nothing misleading on failure.

| Code | Meaning | Deploy action |
| --- | --- | --- |
| 0 | Success | Treat as success |
| 3010 | Success, reboot required | Treat as success |
| 1641 | Success, reboot initiated | Treat as 0 (success) |
| 1605 | Product not found | Treat as success on a Remove operation only |
| 1638 | Another version installed | Treat as success when the product code is already installed |
| 1618 | Another installation in progress | Retry, not success |

For MSI-based packages, see the generated metadata specification in
`docs/Tanium-Deploy-Package-Metadata-Specification.md`. The pipeline and module
design documents under `docs/` (`Pipeline-Automation-Design.md`,
`TaniumDeployPackage-Module-Design.md`) are proposals, not current rules.

Checked by review.

## Admin and API scripts

### R-28 Run from an admin workstation

Rule: an admin/API script runs from an admin workstation, outside Tanium. It MAY use
PowerShell 7, and MUST declare elevation with `#Requires -RunAsAdministrator` when
it needs it. It MUST check that the required Tanium components exist and handle a
missing component. Its module dependencies follow R-32.

Checked by review.

### R-29 Full comment-based help

Rule: an admin/API script and its functions MUST support `Get-Help` with at least
two `.EXAMPLE` entries, and every parameter documented with `.PARAMETER`.

Checked by #45 (presence) and #48 (grade Complete).

### R-39 Agent-callable scripts

Rule: an admin/API script that an AI agent may run by itself is marked with this comment on a line of
its own. Put it below the `#Requires` line, where a reader looks for it; the gate accepts it anywhere:

```powershell
#Requires -Version 7.4
# agent-callable
```

The marker is opt-in, and this rule applies only to marked scripts. A sensor, a platform package or a
Deploy package MUST NOT have it: Tanium runs those, and R-13 keeps them on Windows PowerShell 5.1. A
marked script does its work through the `AgentContract` module, as the
[agent-callable scripts guide](./docs/guides/agent-scripts.md) shows. The other rules for admin scripts
still apply.

Launch rule: start a marked script with `pwsh -NoProfile -NonInteractive -File <script>`, never with
`-Command`. With `-Command`, PowerShell reads the arguments as code, and an exit code other than 0
becomes 1.

Checked by machine:

| Pattern gate rule | Requires |
| --- | --- |
| `agent-marker` | the marker, in every script that calls `Invoke-AgentContract` |
| `agent-requires` | `#Requires -Version 7.4` |
| `agent-contract` | an `Import-Module` of `AgentContract.psd1` through `$PSScriptRoot`, with the path written in that command and outside any branch; `Invoke-AgentContract` as the last statement; no `exit`, and no `return` that ends the script |
| `agent-parameter` | `SupportsShouldProcess`, `[switch]$Describe`, `[switch]$Apply` and `[string]$PlanToken` |
| `agent-output` | no `Write-Host`, `Out-Host`, `Out-Default`, `[Console]`, `$Host.UI` or `$PSCmdlet` output anywhere, and no `Write-Output`, `Write-Warning` or bare value outside a function or script block |
| `agent-json-depth` | `-Depth` on every `ConvertTo-Json` |

`Write-Warning` and output are allowed inside the `GetItem`, `TestItem` and `SetItem` blocks, because
the module collects them. The blocks of `ForEach-Object`, `&` and `.` count as the code around them. The
module checks the rest of the parameter table on every run, and stops with exit code 70 when it is wrong.

Each marked script also needs a case file in `Tests/AgentReplay/`. `Tests/AgentReplay.Tests.ps1` uses it
to run the script the way an agent misuses it: paths outside the root, missing and out-of-range values,
no token or the token of another plan, too many items, an invented flag, and the same apply run twice.
CI fails when a marked script has no case file. The
[guide](./docs/guides/agent-scripts.md#agent-replay-cases) describes the file.

Needs review. The gate does not run the code, and the replay sees only the paths that it runs:

- How the script is started: documentation, scheduled tasks and agent instructions follow the launch rule.
- Nothing else prints before the contract call: a command whose output is not captured, a function that
  prints, or an import without `3>$null`.
- Nothing else ends the script before the contract call, such as an error or `[Environment]::Exit()`.
- A splatted `ConvertTo-Json` has a `Depth`, and every `-Depth` is deep enough for the data.
- `GetItem` changes nothing and lists the wanted result, `TestItem` checks what `SetItem` changes, and
  `SetItem` changes only its item.
- `PathProperty` names every item property that holds a path, and `MaxItem` is a sensible limit.
- No secret is in an item, a warning or a message.

Why: an agent acts on exit codes and on what it reads from stdout, and it repeats and guesses. One
stray line breaks the JSON, and a script without a dry run and a token changes things on the first guess.

Checked by the `agent-*` rules of the [pattern gate](#pattern-gate), which skip the test folders of
`.pattern-gate.toml`, and by the replay in `Tests/AgentReplay.Tests.ps1`.
`Tests/PatternPolicy.Tests.ps1` has a passing and a failing example of each gate rule. The review
points above, and the folder of the script, are checked by review. The rule comes from
jesse-slaton/powershell-utilities#375 and jesse-slaton/powershell-utilities#376.

## Package and sensor combo

### R-30 Work over 1000 ms

Rule: when a read operation would exceed the sensor runtime limit (rule R-18), split
it into a package and sensor combo (issue #13). The package performs the long
operation and writes a result artifact to a defined path. The sensor reads the
artifact in under 1000 ms and returns the result, with a distinct error row when the
artifact is missing, empty, or unreadable.

Checked by review.

## Enforcement

### R-31 Baseline

Rule: every rule above is an error for new and changed code. Violations that already
exist are recorded in a checked-in baseline with one entry per file and per rule.
CI fails on a violation that is not in the baseline, and fails when a baselined
violation has been fixed but its entry is still listed, so the baseline only ever
shrinks. A PR that edits a file makes that file compliant and removes its baseline
entries in the same PR.

Checked by #44.

### Pattern gate

`Tools/Test-ScriptPatterns.ps1` parses every tracked `.ps1` and `.psm1` outside the configured
skip paths and fails on code patterns that keep reaching review (#176). It prints
`path:line rule message`, exits 1 on a new error-level finding, a stale baseline entry, or a
baseline entry added or raised over the base, and 0 otherwise.

| Rule | Severity | Detects |
| --- | --- | --- |
| `move-force-replace` | error | `Move-Item -Force` in `Packages/` or `Sensors/` (not a transactional replacement) |
| `literal-path` | error | a variable given to `-Path`, or positionally, where `-LiteralPath` exists |
| `web-timeout` | error | `Invoke-WebRequest` or `Invoke-RestMethod` without `-TimeoutSec` |
| `shouldprocess-try` | error | `$PSCmdlet.ShouldProcess` outside a `try` |
| `silentlycontinue-comment` | error | `-ErrorAction SilentlyContinue`/`Ignore`, or a preference set to them, with no comment on the line or the line above |
| `ps51-syntax` | error | ternary, `??`/`??=`, `&&`/`\|\|`, `?.`/`?[]`; detected on a host that can parse the file |
| `parse-error` | error | the file does not parse at all; on 5.1 that covers the constructs above too |
| `agent-*` | error | six rules for [agent-callable scripts](#r-39-agent-callable-scripts) (R-39) |
| `fixed-temp-name` | warning | a string constant ending in `.tmp` |
| `nested-confirm` | warning | a file write in a `SupportsShouldProcess` function outside the gate, without `-WhatIf:$false -Confirm:$false` |
| `test-child-stderr` | warning | in `Tests/`, `2>&1` in a block without `$ErrorActionPreference = 'Continue'` |

Suppress one line with `# pattern-ok: <rule-id> <reason>` on the line or the line above. A
suppression with no reason, or naming an unknown rule, is itself a finding.

Per-repository scope and severity overrides live in `.pattern-gate.toml`: the endpoint and test
folders, skipped paths, and a `[severity]` table. Findings that predate the gate are recorded in
`.pattern-baseline.psd1`, one count per file and rule. A new error-level occurrence fails (a new
warning is reported but does not fail by itself); an entry that records more than the tree has
fails; and an entry added or raised over the base, or an error-level finding that replaces a
baselined one at the same count, also fails because the gate compares both the baseline and the
findings with the base ref. A warning replacement is reported but does not fail. The base
comparison needs a resolvable base ref: a shallow checkout without the base branch skips it, so
pass `-BaselineBase <ref>` when the gate cannot resolve one. The baseline therefore only shrinks (R-31). The internal `suppression` rule cannot be turned
off.

The gate and its tests are synced by hand from powershell-utilities, which runs PowerShell 7
only (jesse-slaton/powershell-utilities#233 dropped its 5.1 CI leg). When syncing, keep two
local differences, or the Windows PowerShell 5.1 Pester job fails:

- `#Requires -Version 5.1` on line 1 of `Tools/Test-ScriptPatterns.ps1`; upstream declares 7.0,
  which 5.1 refuses to load, so the whole `PatternPolicy` suite fails there.
- The 5.1/7 split in `Tests/PatternPolicy.Tests.ps1`: on 5.1 the 7-only fixtures do not parse,
  so the gate reports `parse-error` there and `ps51-syntax` only on PowerShell 7.

Checked by #176.
