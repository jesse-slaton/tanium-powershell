# Archived scripts

A retired script leaves `main`: it is removed with `git rm`, and this table is the record. There
is no `Archive/` folder. Each row gives the path the script had, the last commit that contained
it, the date of that commit, and what replaces it or why it retired. Restore one with
`git restore --source=<commit> -- <path>`, which recreates the parent directories. `git show
<commit>:"<path>"` also works, but its output has to be redirected into a directory that already exists.

| Path | Last commit | Date | Replaced by, or why it retired |
|---|---|---|---|
| `Archive/Deploy-Packages/Invoke-Win10Upgrade/Invoke-Win10Upgrade-Package.ps1` | `e2afeed` | 2025-10-14 17:35 PDT | Legacy Windows 10 in-place upgrade Deploy wrapper (5.1-only `Get-WmiObject`, Windows 10 is out of support); nothing replaces it (#28, #50). |
