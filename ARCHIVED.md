# Archived scripts

A retired script leaves `main`: it is removed with `git rm`, and this table is the record. There
is no `Archive/` folder. Each row gives the path the script had, the last commit that contained
it, the date of that commit, and what replaces it or why it retired. Restore one with
`git restore --source=<commit> -- <path>`, which recreates the parent directories. `git show
<commit>:"<path>"` also works, but its output has to be redirected into a directory that already exists.

| Path | Last commit | Date | Replaced by, or why it retired |
| --- | --- | --- | --- |
| `Archive/Deploy-Packages/Invoke-Win10Upgrade/Invoke-Win10Upgrade-Package.ps1` | `e2afeed` | 2025-10-14 17:35 PDT | Legacy Windows 10 in-place upgrade Deploy wrapper (5.1-only `Get-WmiObject`, Windows 10 is out of support); nothing replaces it (#28, #50). |
| `Packages/Office/TaniumClient.psd1-Package.ps1` | `8bd1736` | 2026-11-27 15:11 PST | Manifest of a third-party TaniumClient module (author `Jason Wasser @wasserja`, copyright `(c) 2021 Tanium. All rights reserved.`). No upstream resolves: the documented `Tanium/Utilities` repository is gone, the module is not on the Gallery, and the GUID appears in no public repository. A license that reserves all rights cannot sit in an MIT repository, and the manifest exported 153 functions while only 120 had a file here, so it described a module this repository does not have. Nothing replaces it (#29). |
