# Claude Context for tanium-powershell

## Repository Purpose
PowerShell sensors (read-only data collection) and packages (state-changing deployments) for Tanium endpoint management platform. Scripts run on production endpoints at scale.

## Current State
- **Status**: Past the initial import; M2 (CI, linting and git hooks) is closed, M1 (repo hygiene and test foundation) is in progress
- **Active branch**: `main`; each change is a short-lived branch and a pull request against it
- **Created**: 2025-10-14 from monolithic script collection reorganization

## Repository Structure
```
tanium-powershell/
  Admin/           # Administrative scripts, grouped by topic
  Sensors/         # Read-only data collection scripts (run frequently on endpoints)
  Packages/        # State-changing deployment packages, with Templates/
  Deploy-Packages/ # Guides for building Tanium Deploy packages
  Modules/         # PowerShell modules
  Tests/           # Pester tests
  Tools/           # Git hooks, scanners and repository scripts
  docs/            # Documentation
```

## Key Standards & Documentation
- **DOCUMENTATION_STANDARDS.md**: Required patterns for all scripts
- **README.md**: Prerequisites, tests, git hooks and contribution rules
- **ARCHIVED.md**: Retired scripts, and how to restore one

## Owner Requirements
The repository owner requires assistance with:

1. **Headers/Comments**: Complete, consistent comment-based help for all scripts
2. **Parameters**: Standardized common parameters across similar scripts (e.g., -Force, -WhatIf)
3. **Pester Tests**: Test coverage for all functionality
4. **Documentation**: General usage documentation and patterns

## Critical Context
- Scripts execute on production endpoints at scale
- Performance matters (sensors have <1000ms execution time requirements)
- Resource-intensive operations need rate limiting to prevent endpoint impact
- Changes must be production-ready and enterprise-quality

## Development Workflow
1. Follow naming conventions
2. Write tests for all new scripts
3. Add comment-based help to all functions
4. Run PSScriptAnalyzer before committing
5. Use feature branches for changes
6. Documentation changes go through the same review process as code
7. Save PowerShell files as UTF-8 (with a BOM when non-ASCII), never UTF-16; pull requests are scanned for credentials (see README Contributing)

## Coding Standards

### Naming Conventions
- **Functions/Cmdlets**: PascalCase (e.g., `Get-UserData`, `Write-Log`)
- **Parameters**: camelCase (e.g., `$userName`, `$logPath`)
- **Variables**: camelCase (e.g., `$myVariable`, `$itemCount`)

### Output and Logging
- **Avoid Write-Host** in non-TUI scripts - use appropriate cmdlets:
  - `Write-Output` for pipeline data
  - `Write-Verbose` for detailed operation info
  - `Write-Information` for informational messages
  - `Write-Warning` for warnings
  - `Write-Error` for errors
- **Exception**: Write-Host is acceptable for TUIs and interactive menus
- **Use Write-Log function** for logging:
  - Custom Write-Log function should be used extensively
  - Function must create log path if it doesn't exist
  - Implement consistent logging across all scripts

### PSScriptAnalyzer
- All scripts must pass PSScriptAnalyzer with no errors
- Fix warnings where practical
- Document any intentional rule suppressions

## Git Commit Preferences
- **NEVER** include co-authored attributions (no "Co-Authored-By: Claude" lines)
- Keep commit messages concise and descriptive
- Reference issue numbers when applicable

## Related Repository
- **powershell-utilities**: Separate repo with its own context (see `.claude/context.md` there)

## Where the Work Is
Each milestone has an epic listing its sub-issues, and the roadmap is #5. M1 repo hygiene and test
foundation is #20; its open items are the stale references in these documents (#21), the fate of
the generated `docs/` pages (#23), the provenance audit of vendored code (#29) and the dependency
list (#30).

---
Last Updated: 2026-12-01
