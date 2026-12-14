# Branch protection ruleset for main

`main.json` is the repository ruleset that protects the default branch (issue #38). It is
recorded here so the protection is reviewable and reproducible. Applying it is a maintainer
action; nothing in CI applies it.

## What it enforces

- Pull request required: nothing lands on `main` by direct push. Required approvals are 0
  (a sole maintainer cannot approve their own PR), and every review thread must be resolved
  before merge.
- Required status checks (the job `name:` values, which is what GitHub reports as the check
  context). The branch must also be up to date with `main` (`strict_required_status_checks_policy`):
  - `Pester (Windows PowerShell 5.1)` (`.github/workflows/test.yml`)
  - `Pester (PowerShell 7)` (`.github/workflows/test.yml`)
  - `gitleaks` (`.github/workflows/gitleaks.yml`, the credential scan)
  - `Workflow lint (actionlint, zizmor)` (`.github/workflows/test.yml`)
- No force pushes (`non_fast_forward`) and no deletion of `main`.
- Linear history (`required_linear_history`). This is compatible with squash merges, which
  produce linear history.
- No bypass actors (`bypass_actors` is empty), so the maintainer is bound too. GitHub does not
  require a bypass actor. If a break-glass path is ever needed, add one deliberately.

Deliberately not required: `PSScriptAnalyzer (informational)` (informational by design),
`Label from referenced issues` and `Milestone from referenced issues` (both skip Dependabot PRs
via a job `if:`, and a skipped required check would block those PRs forever).

## paths filters on required checks

None of the four workflows has a `paths` or `paths-ignore` filter today: `test.yml` runs on every
`pull_request` and on `push` to `main`; `gitleaks.yml` on every `pull_request_target` and on
`push` to `main`; `pr-labels.yml` and `pr-milestone.yml` filter only on event `types`. A required
check must never gain a `paths` or `paths-ignore` filter: a workflow that does not run leaves its
check "Expected" and the PR unmergeable. Likewise, renaming a required job requires updating
`main.json` and the live ruleset in the same change.

## Apply

```bash
gh api --method POST repos/jesse-slaton/tanium-powershell/rulesets --input .github/rulesets/main.json
```

Squash-only merging is enforced by the `allowed_merge_methods` parameter of the `pull_request`
rule, so a merge commit or a rebase merge cannot land on `main`. The repository-wide merge
settings are a separate, optional belt-and-braces change; this ruleset does not depend on them:

```bash
gh api --method PATCH repos/jesse-slaton/tanium-powershell -F allow_squash_merge=true -F allow_merge_commit=false -F allow_rebase_merge=false
```

## Verify

```bash
gh api repos/jesse-slaton/tanium-powershell/rulesets
gh api repos/jesse-slaton/tanium-powershell/rulesets/<id>
```

Check `enforcement` is `active`, and that a direct push to `main` is rejected.

## Update

Edit `main.json` in a PR, then, after merge, apply it to the existing ruleset (get `<id>` from the
list command above):

```bash
gh api --method PUT repos/jesse-slaton/tanium-powershell/rulesets/<id> --input .github/rulesets/main.json
```
