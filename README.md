# tanium-powershell

## Status

Past the initial import. M2 (CI, linting, and git hooks) is closed; M1 (repo hygiene and test
foundation) is in progress. Each milestone has an epic that lists its own work.

## Purpose

PowerShell sensors and packages for Tanium endpoint management platform

## Current State

Work is tracked by milestone, one epic per milestone. The roadmap and the ordering rationale are
in #5.

| Milestone | Epic |
| --- | --- |
| M1 repo hygiene and test foundation | #20 |
| M2 CI, linting and git hooks | #32 (closed) |
| M3 coding standards | #41 |
| M4 inventory, retirement and cross-repo migration | #49 |
| M5 comment-based help | #3 |
| M6 legacy API modernization | #57 |
| M7 Pester behavior tests | #62 |
| M8 package and sensor patterns, Deploy tooling | #63 |

## Structure

```text
tanium-powershell/
  Admin/           # Administrative scripts, grouped by topic
  Sensors/         # Read-only data collection scripts
  Packages/        # State-changing deployment packages, with Templates/
  Deploy-Packages/ # Guides for building Tanium Deploy packages
  Modules/         # PowerShell modules
  Tests/           # Pester tests
  Tools/           # Git hooks, scanners and repository scripts
  docs/            # Documentation
```

### Retiring scripts

A retired script leaves `main`: remove it with `git rm`, along with its docs page and test.
There is no `Archive/` folder. [ARCHIVED.md](./ARCHIVED.md) is the record, with one row per
retired script (its former path, the last commit that contained it, and what replaces it or why
it retired). Restore one with `git restore --source=<commit> -- <path>`, which recreates the parent
directories.

## Prerequisites

- Optional, for the Markdown check in the [git hooks](#git-hooks): Node.js 22 or later (with npm),
  which the pinned `markdownlint-cli2` requires.

### Required PowerShell Modules

```powershell
# Install required modules
Install-Module PSScriptAnalyzer, Pester -Scope CurrentUser -Force

# For specific scripts, you may also need (see EXTERNAL_REPOS.txt):
# Install-Module PSSQLite -RequiredVersion 1.1.0 -Scope CurrentUser
# Install-Module MSCatalogLTS -RequiredVersion 2.1.0.2 -Scope CurrentUser
# The MSI module's only Gallery release is a prerelease, which PowerShellGet on 5.1 cannot
# install. From PowerShell 7: Install-PSResource MSI -Prerelease
```

### External dependencies

No script depends on another repository. See `EXTERNAL_REPOS.txt` for the PowerShell Gallery modules
that scripts load (PSSQLite, MSCatalogLTS, MSI), the dev and CI tools, and why no baseline scan tool
is a dependency.

## Running the tests

The tests need Pester 5. Windows PowerShell 5.1 ships an older, Microsoft-signed Pester 3.4.0 that
blocks a plain install, so install with `-SkipPublisherCheck` and import version 5 explicitly
(otherwise the inbox 3.4.0 module is loaded):

```powershell
Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force -SkipPublisherCheck
```

From the repo root:

```powershell
Import-Module Pester -MinimumVersion 5.0
Invoke-Pester -Path ./Tests -Output Detailed
```

The test files in the `PowerShell7Only` list of `Tests/shards.psd1` need PowerShell 7.4. On Windows
PowerShell 5.1, leave them out:

```powershell
$config = New-PesterConfiguration
$config.Run.Path = './Tests'
# Pester compares full paths, so each entry becomes a wildcard.
$config.Run.ExcludePath = (Import-PowerShellDataFile -Path ./Tests/shards.psd1).PowerShell7Only -replace '^\.', '*'
Invoke-Pester -Configuration $config
```

Each file in `Tests/Unit` is a stub for one script. A stub finds its script by exact file name
and checks it with the PowerShell parser. It never runs the script, so the suite does not change
the machine it runs on. The exceptions are `AgentContract.Tests.ps1` and `../AgentReplay.Tests.ps1`,
which run sample scripts in temporary folders. A stub whose script is missing or ambiguous fails with a message that
names the script. The shared helpers are in `Tests/TestHelpers.psm1`.

## Git hooks

Optional hooks catch encoding, formatting, analyzer, spelling, Markdown, and grammar
problems before CI does. Nothing is installed until you run, once per clone (needs PowerShell 7
and the pinned test dependencies from `Tests/Install-TestDependencies.ps1`):

```powershell
pwsh -NoProfile -File Tools/Install-GitHooks.ps1
```

The installer writes two small shims into the clone's hooks directory
(`git rev-parse --git-common-dir`, so linked worktrees work). It never writes git
configuration and never sets `core.hooksPath`; when a `core.hooksPath` is already in effect, it
prints a notice and leaves git configuration unchanged, while still writing the shims to the
common hooks directory (git runs them only if the configured hooks path chains to that
directory). It refuses to overwrite a hook it did not write unless you pass `-Force`, which
copies the old hook to a backup and then replaces it in one atomic step, so the old hook stays
active until the new shim is ready; `-Confirm` asks once per hook. `-Uninstall` removes only
its own shims. A checkout that predates a hook script skips that hook with a notice. The logic
lives in `Tools/Hooks/` and updates with the repository.

- **pre-commit** checks the staged `.ps1`, `.psm1` and `.psd1` files: the encoding rule
  (the same rule as `Get-PowerShellEncodingProblem` in `Tests/TestHelpers.psm1`; the hook keeps
  its own copy in `Tools/Hooks/GitHooks.psm1`, so it never loads test code), formatting with
  `Invoke-Formatter` (the layout rules from `PSScriptAnalyzerSettings.psd1` when that file
  exists, otherwise the four layout rules: braces, whitespace, 4-space indentation) and
  PSScriptAnalyzer at Error severity. It takes about a second on a small commit and does
  nothing (for the PowerShell checks) when no PowerShell file is staged. On a formatting failure run
  `pwsh -NoProfile -File Tools/Hooks/pre-commit.ps1 -Fix`, then `git add` the files.
  `-Fix` rewrites in place on Windows and writes a `<file>.formatted` sidecar on macOS and Linux
  (keeping the source file mode) for you to review and move over the file; it refuses symbolic
  links, junctions, or other reparse points in the path, hard-linked files on Windows (where it
  rewrites in place), and staged blobs that change during the run.
- **pre-commit text checks** run on every commit that stages text, including a docs-only one,
  before the PowerShell early exit. They judge the staged content, and messages show repository
  paths.
  - `typos` checks spelling in all staged text files (`.typos.toml`). `markdownlint-cli2` checks
    the structure of staged Markdown (`.markdownlint-cli2.jsonc`, line length off).
  - Both skip with a printed notice when the tool is not installed, so a missing tool never
    blocks a commit. CI always runs them (job `text-check`), and so does the local gate
    (`.gates.toml`, skipped there too when the tool is absent; for Markdown the gate uses only
    the locked `Tools/Lint` install, never a global copy).
    A `TYPOS_BIN` or `MARKDOWNLINT_CLI2_BIN` override that names a missing file blocks instead.
    CI pins the versions in `.lint-tools.toml` (typos by checksum, markdownlint-cli2 through the
    committed `Tools/Lint/package-lock.json`), and the hook notes a local version that differs.
    Install `typos` from <https://github.com/crate-ci/typos>, and the pinned `markdownlint-cli2`
    with `npm ci --prefix Tools/Lint --ignore-scripts`, as CI does; it needs Node.js 22 or later
    (its `engines` requirement). That install uses the lockfile and its security overrides, and
    the hook finds it there before any copy on `PATH`; a global npm install skips both.
  - The hook exports only the root `.markdownlint-cli2.jsonc` and root `.gitignore`, so nested
    Markdown configs and nested ignore files are not applied by the hook. CI and the gate run
    markdownlint-cli2 over the whole tree, so they do apply them.
  - A staged path that contains a newline cannot be passed to `typos` and blocks the commit.
    A config file (`.typos.toml`, `.markdownlint-cli2.jsonc`) that is staged for deletion is
    treated as absent, not read from the working tree.
  - A renamed file counts as a new file, so its whole content is checked.
  - The grammar check runs `bin/prose_check.py` from a prose-tooling checkout (`PROSE_TOOLING_DIR`,
    default `~/Developer/prose-tooling`, using its `.venv` Python) on staged Markdown. A missing
    default checkout skips with a notice, but a `PROSE_TOOLING_DIR` or `PROSE_TOOLING_PYTHON` that
    you set and that does not exist blocks. The validated server is passed to the client with
    `--server`. Relative override paths (`TYPOS_BIN`, `MARKDOWNLINT_CLI2_BIN`, `PROSE_TOOLING_DIR`,
    `PROSE_TOOLING_PYTHON`) are relative to the repository root, where Git runs the hook. Exit 1
    blocks. Exit 2 means the client could not reach or start the local LanguageTool server, and
    the hook blocks with the command to start it (`bin/prose-lint-server.sh start`). The client
    may start, and on first use pull, the LanguageTool container. A missing checkout skips with a
    notice.
  - Content goes only to a local server. The effective `PROSE_LINT_SERVER` (default
    `http://localhost:8081`) must be a loopback URL, or the hook blocks. The client runs with
    proxy variables cleared.
  - The grammar check is not run in CI or the gate; it needs a local LanguageTool server.
- **pre-push** runs the local gate (`.gates.toml`) through the gate-runner when one is found
  (`$env:TANIUM_GATE_RUNNER`, `~/.claude/scripts/gate-runner.py`, or `gate-runner` on PATH),
  otherwise the Pester suite directly. It runs the full suite, so it takes longer.
  It ignores the remote name and URL that Git passes. Before the gate starts, it clears the
  repository variables that Git can export (`git rev-parse --local-env-vars`), so the tests cannot
  write to the real repository.

Some files still differ from the layout rules until the analyzer settings work (issue #44)
reformats them, so touching one fails pre-commit until you run `-Fix`.

To skip a hook once, use `git commit --no-verify` or `git push --no-verify`. That is a human's
call: an automated agent must fix the failure instead.

## Getting Started

1. Install the prerequisites listed above.
2. Run the suite as described under Running the tests.
3. Install the optional hooks as described under Git hooks.
4. Read `DOCUMENTATION_STANDARDS.md` before writing a script; it holds the rules this repository
   enforces.

## Contributing

1. Follow the naming and structural conventions in `DOCUMENTATION_STANDARDS.md`
2. Write tests for all new scripts
3. Add comment-based help to all functions
4. Run PSScriptAnalyzer before committing
5. Create feature branches for changes
6. Never commit a credential. Every pull request is scanned with
   [gitleaks](https://github.com/gitleaks/gitleaks) using the rules in `.gitleaks.toml`
   (the gitleaks defaults plus PowerShell patterns such as
   `ConvertTo-SecureString -AsPlainText`, connection-string passwords and literal
   `-Password` or `-Token` values). If the scan flags a harmless value, fix the rule or
   the value first. As a last resort for a real false positive, add a `gitleaks:allow`
   comment on the same line, and say why in the pull request. CI ignores that comment
   and any `.gitleaksignore` file, so it only silences a local `gitleaks` run. To let a
   value through in CI, an allowlist entry in `.gitleaks.toml` must merge first (the
   scan uses the copy of that file from the pull request's base commit).
7. Keep UTF-16 out of the repository. Secret scanners cannot read it, so CI fails any added
   or changed file, of any type, that starts with a UTF-16 byte order mark. `.ps1`, `.psm1`
   and `.psd1` files must also be UTF-8 (with a byte order mark when they hold non-ASCII
   text), never UTF-16 without a byte order mark either. `Tests/Encoding.Tests.ps1` is the
   fast local check, and the Gitleaks workflow enforces both rules on every commit of a pull
   request, so re-encoding the file in a later commit does not clear it.

## Documentation

- [DOCUMENTATION_STANDARDS.md](./DOCUMENTATION_STANDARDS.md) - required patterns for every script
- [ARCHIVED.md](./ARCHIVED.md) - retired scripts, and how to restore one
- [Agent-callable scripts](./docs/guides/agent-scripts.md) - how to write an admin script that an AI
  agent may run
- `docs/` - hand-written design notes plus the per-script pages generated from the tree; what
  becomes of those generated pages is tracked in #23

## Next Steps

Every open item is an issue under a milestone epic, listed in the table above. The roadmap, and
why the milestones are ordered this way, is in #5.
