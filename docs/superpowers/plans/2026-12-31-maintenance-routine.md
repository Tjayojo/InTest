# Maintenance Routine Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A new advisory is reported within a day, fixture advisories stop blocking unrelated work, and each week's updates and any shipped advisory arrive as one reviewed, ready pull request that a human approves.

**Architecture:** Detection is deterministic and lives in GitHub Actions: a daily workflow audits `main` and the latest release tag and maintains one rolling issue. Repair is a scheduled Claude run on the maintainer's machine, packaged as a slash command, two custom agents and a saved workflow, which always ends at a pull request and never merges. The logic both halves share is a PowerShell module with Pester tests.

**Tech Stack:** PowerShell 7 (`pwsh`), Pester 5, GitHub Actions, the `gh` CLI, MSBuild/NuGet audit, MSTest (`InTest.Architecture.Tests`), Claude Code custom agents, skills and workflows.

**Spec:** `docs/superpowers/specs/2026-12-31-maintenance-routine-design.md`. Slugs in square brackets below that are not defined in this plan are defined there.

## Global Constraints

- Nothing built here may merge a pull request or publish a package. Automation stops at a ready PR.
- The scheduled routine never edits anything under `.github/`. (Tasks in this plan do, as ordinary reviewed changes; the constraint is on what runs unattended.)
- Shell: one step per call. No `;`, `&&`, loops or pipelines that mix reading with changing state. No `git -c`.
- Every restore run as an experiment or by the routine uses an isolated cache: `NUGET_PACKAGES=<scratch dir>`. Never read or write `~/.nuget/packages`.
- Suites that shell out to `dotnet test` run with `env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u AI_AGENT`.
- `InTest.Golden.Tests` is run only by the orchestrator, in the background, never by a task's implementer.
- Third-party actions are pinned by commit SHA. Reuse the pins already in `.github/workflows/release.yml`: `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1`, `actions/setup-dotnet@0f4a354dd5547a28c70b7853dbd95d5b67886e73 # v6.1.0`, `actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0`.
- Workflows use `defaults.run.shell: pwsh` and a workflow-level `permissions: contents: read`, widened per job only.
- Stable dependencies only. `TreatWarningsAsErrors` stays on. Central package management stays the only place a version lives.
- Comments explain why, and say how a claim was established ("measured", with the command) or that it was not.
- Response times, copied from the spec: shipped high or critical — ready PR within **2 days** of the advisory, published release within **7 days**. Shipped moderate or low, and a shipped deprecation with a supported replacement — next weekly PR, release within **30 days**. Fixture only — next weekly PR, no release.
- Preserve existing line endings. Wrap prose at about 100 columns.

## Review Focus

Failure modes the spec implies that are most likely to bite, each pinned by a test in the task named:

1. **The restore fails for a reason that is not an advisory** (network, a missing package). The audit must fail its run and leave the issue untouched, never report clean. — Task 3.
2. **The same package is vulnerable in a shipped project and in a fixture.** It is classified shipped regardless of the order projects are read in. — Task 2.
3. **An advisory's publication date cannot be fetched.** The finding is still listed, with the date and due dates shown as unknown; it is never dropped. — Task 3.
4. **There is no release, or the latest tag cannot be checked out.** The audit covers `main` only and says so in the issue; it does not treat the missing ref as clean. — Task 3.
5. **The maintainer has uncommitted work in the checkout when the scheduled run fires.** The run changes nothing in that working tree. — Task 8 (`[own-worktree]`), proven in Task 9.

## Decisions this plan adds

- **`[packable-means-shipped]`** — "shipped" is defined mechanically as *packable*. Audit warnings are demoted where `IsPackable` is `false`, which every project under `samples/`, `tests/` and `examples/` already sets and none of the five under `src/` does. A new packed project is strict with no further edit. This needs `Directory.Build.targets`, not `Directory.Build.props`: `IsPackable` is set in the project body, which is evaluated after the props file.
- **`[pester-for-scripts]`** — the scripts under `scripts/ci/` have no unit tests today. The audit's classification and state logic gets Pester tests, run in the `fast` CI job. Rejected: a C# tool project plus a seventh test suite for about two hundred lines of logic; and no tests at all, for the one component whose failure mode is silently reporting clean.
- **`[script-from-main]`** — the audit scripts always come from `main`, even when auditing the tree at a release tag, because an older tag does not contain them. `-TreeRoot` is separate from the script's own location.
- **`[audit-restore-without-audit]`** — the audit restores with `-p:NuGetAudit=false`, then asks `dotnet list package` for findings. With audit off, any restore failure is by construction not an advisory, which is what makes Review Focus 1 checkable.
- **`[comment-on-new]`** — editing an issue body notifies nobody. When a finding appears that the previous run did not list, the audit adds a comment naming it.
- **`[holds-file]`** — `scripts/maintenance/holds.json` is the one machine-readable list of what is deliberately held back. The explanations stay where they are (comments in `Directory.Packages.props` and `.github/dependabot.yml`); each entry points at its explanation.
- **`[one-mode-per-run]`** — a scheduled run does at most one thing, chosen in the order `security`, `repair`, `post-release`, `weekly`. One writer, one PR.
- **`[own-worktree]`** — the routine never works in the maintainer's checkout. Each run creates a fresh worktree from `origin/main` under `.worktrees/` and removes it afterwards. It was `.claude/worktrees/` until the first real run measured that location as unwritable (`SKILL.md` step 2). Fresh each time, because a long-lived worktree here keeps stale line endings.
- **`[labels-are-state]`** — the routine remembers what it has done through PR labels and a marker in the PR body, never through a local file: `maintenance:weekly`, `maintenance:security`, `maintenance:post-release`, `maintenance:out-of-policy`, `maintenance:repair-attempted`, and, on an issue, `maintenance:needs-you`. A finding's marker is `<!-- finding:<Key> -->`; a mode's, on a needs-you issue, is `<!-- mode:<mode> -->`.
- **`[needs-you]`** — a run that has nothing to open (a security run with no commit or no key its reviewer verified as resolved; a weekly or post-release run with no commit; any of these whose change touched `.github/`) opens a `maintenance:needs-you` issue carrying those markers, so the maintainer hears of it and the mode is not due again every day. An open one answers its findings or the post-release follow-up; a weekly one counts as that week's attempt. The markers on a security PR or issue never come from the implementer: a PR's are the reviewer's `resolvedKeys` among the keys given.
- **`[reviewer-on-sonnet]`** — both agents are pinned to Sonnet. The reviewer's independence comes from what it is given (the diff, not the summary), not from a larger model. This is the planner's call and is cheap to change.
- **`[workflow-name]`** — the saved workflow is `intest-maintenance-run`, because a saved workflow is also run as `/<name>` and the command already owns `/intest-maintenance`.
- **`[judge-the-worktree]`** — the routine's own files (skill, procedures, agents, workflow, scripts) come from the checkout the command runs in, so that the skill and its procedure are never two versions; everything it judges or edits comes from a fresh worktree of `origin/main`, because that checkout may be behind or on another branch.

## File Structure

| Path | Responsibility |
|---|---|
| `Directory.Build.targets` (create) | Demotes NuGet audit warnings where `IsPackable` is `false`. |
| `scripts/maintenance/Maintenance.psm1` (create) | Pure functions: parse, classify, merge, due dates, render, decide what is due. No network, no `gh`. |
| `scripts/maintenance/tests/*.Tests.ps1`, `tests/fixtures/` (create) | Pester tests and recorded `dotnet list` output. |
| `scripts/maintenance/holds.json` (create) | The held-back list. |
| `scripts/maintenance/what-is-due.ps1` (create) | Gathers inputs with `gh`/`dotnet`, calls the module, prints JSON. Read-only. |
| `scripts/ci/dependency-audit.ps1` (create) | Restores one tree and writes its findings as JSON. |
| `scripts/ci/dependency-audit-issue.ps1` (create) | Merges two findings files and creates, updates or closes the rolling issue. |
| `scripts/ci/held-back-review.ps1` (create) | Renders and opens the quarterly checklist issue. |
| `.github/workflows/audit.yml` (create) | Daily audit job; quarterly checklist job. |
| `.github/workflows/build-and-test.yml` (modify) | One Pester step in the `fast` job. |
| `.github/dependabot.yml`, `Directory.Packages.props` (modify) | Major-version ignores; the NSwag hold comment. |
| `tests/InTest.Architecture.Tests/AuditSeverityTests.cs`, `HoldsFileTests.cs`, `MaintenanceRoutineFilesTests.cs` (create) | Guards on the three things that can rot silently. |
| `.claude/agents/intest-maintainer.md`, `intest-maintenance-reviewer.md` (create) | The two agents. |
| `.claude/skills/intest-maintenance/SKILL.md`, `procedures/*.md` (create) | The slash-command entry point and one procedure per mode. |
| `.claude/workflows/intest-maintenance-run.js` (create) | Implement, review, one repair, re-review. |
| `CONTRIBUTING.md`, `CLAUDE.md`, `.gitignore` (modify) | The written routine; pointers; keep `.claude/worktrees/` untracked. |

The work lands as **two pull requests**. Tasks 1–6 are detection and noise reduction, useful on their own. Tasks 7–10 are the scheduled routine, which depends on the issue format and holds file from the first.

---

## Phase 1 — detection and noise (first pull request)

### Task 1: Fixture advisories stop failing the build

**Files:**
- Create: `Directory.Build.targets`
- Test: `tests/InTest.Architecture.Tests/AuditSeverityTests.cs`

**Interfaces:**
- Produces: the rule "audit findings are errors exactly where `IsPackable` is not `false`", which Task 6 documents.

- [ ] **Step 1: Write the failing tests** in `AuditSeverityTests.cs`, in the discovered-not-listed style of `ExampleProjectVersionMarkerTests`:

```csharp
[TestMethod] public void TargetsFileDemotesExactlyTheFourAuditCodesWhereNotPackable()
// Directory.Build.targets exists; contains a PropertyGroup whose Condition is
// "'$(IsPackable)' == 'false'" and whose WarningsNotAsErrors contains
// NU1901;NU1902;NU1903;NU1904 and preserves $(WarningsNotAsErrors).

[TestMethod] public void EveryProjectUnderSrcIsPackableAndSoStaysStrict()
// Discover src/**/*.csproj; fail if none found; none contains <IsPackable>false</IsPackable>.

[TestMethod] public void EveryFixtureProjectDeclaresItIsNotPackable()
// Discover samples/, tests/, examples/ **/*.csproj; fail if none found;
// each contains <IsPackable>false</IsPackable>. Offenders listed by path.
```

- [ ] **Step 2: Run them and confirm the first fails**

Run: `env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u AI_AGENT dotnet test tests/InTest.Architecture.Tests --filter "FullyQualifiedName~AuditSeverityTests"`
Expected: `TargetsFileDemotes…` FAILS (file not found); the other two PASS, confirming `[packable-means-shipped]`'s premise holds today.

- [ ] **Step 3: Create `Directory.Build.targets`** with the one conditional `PropertyGroup`, and a comment stating `[packable-means-shipped]` and why this is a targets file.

- [ ] **Step 4: Measure both directions against a real vulnerable tree.** Commit `65957a7` is `main` before the advisories were pinned.

```bash
git worktree add "<scratch>/audit-exp" 65957a7
```
Copy the new `Directory.Build.targets` into that worktree, then:
`NUGET_PACKAGES=<scratch>/cache dotnet restore <scratch>/audit-exp/samples/Orders.Api/Orders.Api.csproj --force`
Expected: exit **0**, with `warning NU1903` naming `Microsoft.Bcl.Cryptography`.
Then, in the same worktree, add `<PackageVersion Include="YamlDotNet" Version="16.3.0" />` to `Directory.Packages.props` and `<PackageReference Include="YamlDotNet" />` to `src/InTest.Runtime/InTest.Runtime.csproj`, and restore that project the same way.
Expected: exit **1**, `error NU1903`.
If the first restore still errors, NuGet is not reading the property from the targets file: stop and report; do not substitute a different mechanism without saying so. Remove the worktree with `git worktree remove --force`.

- [ ] **Step 5: Record both measured outputs** in the targets file's comment, then run the three tests. Expected: all PASS.

- [ ] **Step 6: Commit** `Directory.Build.targets` and `AuditSeverityTests.cs`.

### Task 2: The audit's logic, as a tested module

**Files:**
- Create: `scripts/maintenance/Maintenance.psm1`
- Create: `scripts/maintenance/tests/Audit.Tests.ps1`, `scripts/maintenance/tests/fixtures/vulnerable-sln.json`, `clean-project.json`, `deprecated.json`
- Modify: `.github/workflows/build-and-test.yml` (the `fast` job)

**Interfaces:**
- Produces, all exported from `Maintenance.psm1`:
  - `Get-ScaffoldPinIds -InitCommandPath <string>` → `string[]`: every package id `InitCommand.cs` scaffolds with a literal version; ids starting `InTest.Runtime` excluded.
  - `ConvertFrom-PackageListJson -Json <string> -Kind <'vulnerable'|'deprecated'> -TreeRoot <string> -Ref <string>` → `Finding[]`.
  - `Finding`: `Ref`, `Project` (relative to `TreeRoot`, forward slashes), `PackageId`, `ResolvedVersion`, `Kind`, `Severity` (lower case; `n/a` when deprecated), `AdvisoryUrl` (empty when deprecated), `IsTransitive`, `Alternative` (the replacement package id a deprecation names, else empty).
  - `Get-FindingClassification -Finding <Finding> -ScaffoldPinIds <string[]>` → `'shipped'` when `Project` starts with `src/` or `PackageId` is a scaffold pin; otherwise `'fixture'`.
  - `Merge-AuditFindings -Main <Finding[]> -Tag <Finding[]> -ScaffoldPinIds <string[]>` → `AuditEntry[]`.
  - `AuditEntry`: `Key` (`<GHSA id>|<PackageId>`, or `deprecated|<PackageId>`), `PackageId`, `Kind`, `Severity`, `AdvisoryUrl`, `Alternative`, `Classification`, `OnMain`, `OnTag`, `Projects`, `FirstSeen` (set by the caller; see Task 3), `State` — `open` (on main), `fixed-on-main-unreleased` (on tag only).
  - `Get-ResponseDue -Entry <AuditEntry> -PublishedAt <datetime?>` → `@{ ReadyPrBy; ReleaseBy }`, each a `datetime` or `$null`, from the response times in Global Constraints. A deprecation has no publication date: a shipped one that names an `Alternative` gets `ReleaseBy` = `FirstSeen` + 30 days; one that names none gets no deadline and is listed only.
  - `Format-AuditIssueBody -Entries <AuditEntry[]> -Published <hashtable Key→datetime?> -MainSha <string> -TagName <string?> -GeneratedAt <datetime>` → markdown ending in `<!-- intest-audit:v1 <base64 of the entries as JSON> -->`. Order: shipped first, then severity high to low, then package id.
  - `Read-AuditIssueMarker -Body <string>` → `AuditEntry[]`, or `$null` when no marker.

- [ ] **Step 1: Capture real fixtures.** In a worktree at `65957a7`, restore with `-p:NuGetAudit=false` and an isolated cache, then save `dotnet list InTest.sln package --vulnerable --include-transitive --format json` as `vulnerable-sln.json`. Save the same command's output for one clean project as `clean-project.json` (it has a `path` and no `frameworks` key). For `deprecated.json`, record `--deprecated --format json` output if any package in that tree is deprecated; if none is, hand-write one from the shape the vulnerable file shows and say so in a comment at the top of the test file.

- [ ] **Step 2: Write the failing tests** in `Audit.Tests.ps1`:

```powershell
It 'reads two fixture findings from the pre-fix tree' {
  $f = ConvertFrom-PackageListJson -Json $vulnerable -Kind vulnerable -TreeRoot $root -Ref main
  ($f.PackageId | Sort-Object -Unique) | Should -Be @('Microsoft.Bcl.Cryptography','YamlDotNet')
  $f | ForEach-Object { $_.Severity | Should -Be 'high' }
  $f | ForEach-Object { Get-FindingClassification $_ -ScaffoldPinIds @() | Should -Be 'fixture' }
}
It 'reads a clean project as no findings, not an error' {
  @(ConvertFrom-PackageListJson -Json $clean -Kind vulnerable -TreeRoot $root -Ref main).Count | Should -Be 0
}
It 'classifies a scaffold pin as shipped even in a tests project' { … 'tests/X/X.csproj', 'NUnit' → 'shipped' }
It 'keeps shipped when a package is vulnerable in src and in a sample, in either order' {
  # Review Focus 2: merge [src finding, sample finding] and [sample finding, src finding]
  # → one entry each time, Classification 'shipped', Projects has both.
}
It 'collapses one advisory across several projects into one entry' { … }
It 'marks an entry on the tag but not on main as fixed-on-main-unreleased' { … }
It 'gives a shipped high finding 2 and 7 days' {
  $d = Get-ResponseDue -Entry $shippedHigh -PublishedAt ([datetime]'2026-12-02')
  $d.ReadyPrBy | Should -Be ([datetime]'2026-12-04'); $d.ReleaseBy | Should -Be ([datetime]'2026-12-09')
}
It 'gives a shipped moderate finding no PR deadline and 30 days' { … ReleaseBy 2027-01-01 }
It 'gives a fixture finding no deadlines' { … both $null }
It 'returns null deadlines when the publication date is unknown' { -PublishedAt $null → both $null }
It 'gives a shipped deprecation with a replacement 30 days from first seen' { FirstSeen 2027-01-01 → ReleaseBy 2027-01-31 }
It 'gives a shipped deprecation with no replacement no deadline' { Alternative '' → both $null }
It 'round-trips entries through the issue body marker' { Read-AuditIssueMarker (Format-AuditIssueBody …) … }
It 'renders the same body for the same input' { two calls with equal arguments → identical strings }
It 'reads the scaffold pin ids from InitCommand.cs' {
  Get-ScaffoldPinIds -InitCommandPath <repo>/src/InTest.Cli/Commands/InitCommand.cs |
    Should -Contain 'MSTest.TestFramework' # and xunit.v3, NUnit, NUnit3TestAdapter, Microsoft.NET.Test.Sdk, Shouldly
  # and Should -Not -Contain 'InTest.Runtime.MSTest'
}
```

- [ ] **Step 3: Run and confirm failure**

Run: `pwsh -NoProfile -Command "Invoke-Pester -Path scripts/maintenance/tests -CI"`
Expected: FAIL, module not found. If Pester 5 is not installed locally, stop and tell the orchestrator: installing a module on the maintainer's machine is their decision.

- [ ] **Step 4: Implement the exported functions** with the signatures above.

- [ ] **Step 5: Run the tests.** Expected: all PASS.

- [ ] **Step 6: Add one step to the `fast` job** in `build-and-test.yml`, after the existing test steps: `Invoke-Pester -Path scripts/maintenance/tests -CI`, with a comment stating `[pester-for-scripts]`. Pester 5 is preinstalled on both runner images; begin the test file with `#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }` so an image without it fails loudly.

- [ ] **Step 7: Commit.**

### Task 3: The daily audit

**Files:**
- Create: `scripts/ci/dependency-audit.ps1`, `scripts/ci/dependency-audit-issue.ps1`, `.github/workflows/audit.yml`
- Test: `scripts/maintenance/tests/AuditScripts.Tests.ps1`

**Interfaces:**
- Consumes: everything Task 2 produces.
- Produces:
  - `dependency-audit.ps1 -TreeRoot <dir> -Ref <label> -OutputPath <file>`: restores `InTest.sln` and each `examples/*` directory holding an `intest.json` with `--force -p:NuGetAudit=false`, lists vulnerable (transitive included) and deprecated packages as JSON, writes `Finding[]` to `-OutputPath`. Exits non-zero, writing no file, if any restore or list command fails.
  - `dependency-audit-issue.ps1 -MainFindings <file> [-TagFindings <file>] -MainSha <sha> [-TagName <tag>] -Repo <owner/name> -InitCommandPath <file> [-DryRun]`: the rolling issue, found by the label `dependency-audit`. `-DryRun` prints the body and the action it would take (`create`, `update`, `comment`, `close`, `none`) and calls nothing that writes.
  - The issue body marker, which Task 7 reads.

- [ ] **Step 1: Write the failing tests** in `AuditScripts.Tests.ps1`:

```powershell
It 'fails and writes nothing when the tree cannot be restored' {
  # Review Focus 1. -TreeRoot is an empty temp directory.
  & pwsh -NoProfile -File scripts/ci/dependency-audit.ps1 -TreeRoot $empty -Ref main -OutputPath $out
  $LASTEXITCODE | Should -Not -Be 0
  Test-Path $out | Should -BeFalse
}
It 'refuses a findings file that does not exist rather than reading it as empty' {
  & pwsh -NoProfile -File scripts/ci/dependency-audit-issue.ps1 -MainFindings $missing -MainSha abc -Repo o/r -InitCommandPath $init -DryRun
  $LASTEXITCODE | Should -Not -Be 0
}
It 'audits main only and says so when there is no tag' {
  # Review Focus 4. Omit -TagFindings and -TagName.
  $text = & pwsh … -MainFindings $twoFixture -MainSha abc -Repo o/r -InitCommandPath $init -DryRun
  ($text -join "`n") | Should -Match 'No release tag was audited'
}
It 'lists a finding whose advisory date cannot be fetched' {
  # Review Focus 3. Use an AdvisoryUrl that is not a GHSA link.
  ($text -join "`n") | Should -Match 'published: unknown'
}
It 'would close the issue only when both refs are clean' { … action 'close' for two empty files; 'none' when no issue is open … }
```
The `-DryRun` path must not need network for these tests: with `-DryRun`, an advisory date is looked up only when `GH_TOKEN` is set.

- [ ] **Step 2: Run and confirm failure.** Run: `pwsh -NoProfile -Command "Invoke-Pester -Path scripts/maintenance/tests -CI"`. Expected: the new tests FAIL, scripts not found.

- [ ] **Step 3: Implement `dependency-audit.ps1`**, in the header-comment style of `scripts/ci/examples.ps1`, stating `[script-from-main]` and `[audit-restore-without-audit]`.

- [ ] **Step 4: Implement `dependency-audit-issue.ps1`.** The advisory date comes from `gh api advisories/<GHSA id> --jq .published_at`. Each entry's `FirstSeen` is carried over from the previous marker when its key was already listed, and is the run's own time otherwise. Behaviour: no entries and no open issue → nothing; entries and no open issue → create with the label (create the label first with `gh label create dependency-audit --force`); entries and an open issue → replace the body, and per `[comment-on-new]` add one comment listing keys absent from the previous marker; no entries and an open issue → comment that both refs are clean, then close.

- [ ] **Step 5: Run the tests.** Expected: all PASS.

- [ ] **Step 6: Prove it end to end against real trees, locally, with `-DryRun`.** Create worktrees at `65957a7` and at tag `1.0.0`. Run `dependency-audit.ps1` on each with an isolated cache, using the scripts from the working branch. Then run the issue script three ways and record the output in the PR description:
  1. main = current branch, tag = `1.0.0` → action `none`, zero entries.
  2. main = `65957a7`, tag = `1.0.0` → action `create`; two entries, both `fixture`, state `open`.
  3. main = `1.0.0`, tag = `65957a7` → two entries, state `fixed-on-main-unreleased`.

- [ ] **Step 7: Write `.github/workflows/audit.yml`.** Triggers: `schedule: cron '17 5 * * *'` and `workflow_dispatch`. One job, `audit`, `ubuntu-latest`, `permissions: { contents: read, issues: write }`, a `concurrency` group so two runs cannot race on the issue. Steps: checkout `main` with `fetch-depth: 0`; setup .NET; resolve the tag with `gh api repos/${{ github.repository }}/releases/latest --jq .tag_name` (an empty result means no release, and the tag steps are skipped); check the tag out into `_tag/` with a second `actions/checkout` using `ref` and `path`; run `dependency-audit.ps1` for each tree; run `dependency-audit-issue.ps1`. Header comment in the house style: why daily, why two refs, why `issues: write` and nothing more, and the 60-day auto-disable with a pointer to Task 7's stale check.

- [ ] **Step 8: Commit.** The workflow cannot be dispatched before it is on `main`; its first real run is Task 6 Step 4.

### Task 4: Quiet Dependabot, and the holds file

**Files:**
- Create: `scripts/maintenance/holds.json`
- Modify: `.github/dependabot.yml`, `Directory.Packages.props`
- Test: `tests/InTest.Architecture.Tests/HoldsFileTests.cs`

**Interfaces:**
- Produces: `holds.json`, an array of `{ "id": <package id or glob>, "kind": "major" | "from-version", "from": <version, when kind is from-version>, "reason": <one sentence>, "liftWhen": <one sentence>, "explainedAt": <file path> }`. Tasks 5 and 7 read it.

- [ ] **Step 1: Write the failing tests** in `HoldsFileTests.cs`:

```csharp
[TestMethod] public void EveryHoldMatchesAPackageThatIsActuallyPinned()
// each id/glob matches at least one PackageVersion in Directory.Packages.props: no dead holds.
[TestMethod] public void EveryHoldSaysWhyAndWhenItLifts()
// reason, liftWhen, explainedAt non-empty; explainedAt exists on disk.
[TestMethod] public void EveryFromVersionHoldNamesItsVersion()
```

- [ ] **Step 2: Run and confirm failure** (file not found).

- [ ] **Step 3: Write `holds.json`** with these entries, each `reason` and `liftWhen` taken from the existing comment it points at:

| id | kind | from | liftWhen |
|---|---|---|---|
| `Microsoft.Extensions.*` | major | | the projects move off `net10.0` |
| `Microsoft.AspNetCore.*` | major | | the projects move off `net10.0` |
| `Microsoft.EntityFrameworkCore.*` | major | | the projects move off `net10.0` |
| `Microsoft.Bcl.Cryptography` | major | | its parent resolves a fixed version, and the pin is removed |
| `YamlDotNet` | major | | its parent resolves a fixed version, and the pin is removed |
| `System.CommandLine` | major | | a deliberate upgrade of the CLI's parser |
| `Swashbuckle.AspNetCore` | major | | taken together with the `ApiDescription.Server` pin |
| `Microsoft.Extensions.ApiDescription.Server` | from-version | `10.0.12` | Swashbuckle resolves `Microsoft.OpenApi` 2.12 or later |
| `NSwag.*` | from-version | `14.8.0` | regenerating `samples/Inventory.Api/Inventory.Api.json` is accepted |

- [ ] **Step 4: Add the NSwag hold comment** beside its two `PackageVersion` lines in `Directory.Packages.props`: 14.8.0 builds cleanly but rewrites the `x-generator` stamp in the committed `Inventory.Api.json` (measured 2026-12-31).

- [ ] **Step 5: Edit `.github/dependabot.yml`.** For each `major` row above, add an `ignore` entry using `update-types: ["version-update:semver-major"]`, with the reason and lift condition in the file's existing comment style and a pointer to `holds.json`. Before writing, read GitHub's Dependabot options reference and confirm that an `update-types` ignore does not suppress security updates; quote the sentence and the date read in the comment. If the documentation says otherwise, stop and report: the spec forbids an ignore that silences a security update. Do not add an ignore for `NSwag.*`: a version-range ignore would cover security updates too, so that hold is enforced by the routine reading `holds.json`, and the comment says so. Update the file's header, which still says there is one workflow file.

- [ ] **Step 6: Run the tests.** Expected: PASS. Also run `PackageVersionCouplingTests`; expected: still PASS.

- [ ] **Step 7: Commit.**

### Task 5: The quarterly held-back review

**Files:**
- Create: `scripts/ci/held-back-review.ps1`
- Modify: `scripts/maintenance/Maintenance.psm1`, `.github/workflows/audit.yml`
- Test: `scripts/maintenance/tests/HeldBack.Tests.ps1`

**Interfaces:**
- Consumes: `holds.json`.
- Produces: `Format-HeldBackChecklist -Holds <object[]> -MajorsAvailable <object[]> -SdkPin <string> -TransitivePins <string[]> -Quarter <string>` → markdown.

- [ ] **Step 1: Write the failing tests:** the checklist contains one unchecked item per hold showing its `liftWhen`; one per major in `-MajorsAvailable` (`{ Id, Current, Latest }`); the SDK pin value; one per transitive pin; and these fixed items verbatim: "`nuget-release` still has a required reviewer", "the `InTest` ID-prefix reservation", "the audit workflow is enabled and ran this week", "the scheduled routine ran this week".

- [ ] **Step 2: Run and confirm failure.**

- [ ] **Step 3: Implement the function and the script.** The script reads `holds.json`, `global.json`, the `Transitive pin for GHSA-` comments in `Directory.Packages.props`, and `dotnet list InTest.sln package --outdated --format json` (a major is available where the latest major exceeds the resolved one), then opens an issue labelled `held-back-review` titled `Held-back review: <Quarter>`. `-DryRun` prints it.

- [ ] **Step 4: Run the tests.** Expected: PASS.

- [ ] **Step 5: Add a second job, `held-back-review`, to `audit.yml`**, on a second schedule `cron '23 6 1 1,4,7,10 *'`, guarded so each job runs only for its own schedule or for a manual dispatch with a `job` input naming it.

- [ ] **Step 6: Commit.**

### Task 6: Write Phase 1 down, and open its pull request

**Files:**
- Modify: `CONTRIBUTING.md`, `CLAUDE.md`, `docs/superpowers/specs/2026-12-31-maintenance-routine-design.md` (status line only)

- [ ] **Step 1: Add a "Maintenance" section to `CONTRIBUTING.md`**, before "Scope requests". It states, for a reader who has seen neither the spec nor this plan: what the daily audit checks and where its result appears; what "shipped" and "fixture" mean and that fixture findings are warnings (`[packable-means-shipped]`); the response-time table; the version-number rule and the dependency-floor rule from `[patch-release-rule]`; what the maintainer does when the audit issue opens; the quarterly review; and the 60-day auto-disable. Update "Continuous integration" to name `audit.yml`, and "Automated dependency updates" for the new ignores and `holds.json`.

- [ ] **Step 2: Update `CLAUDE.md`:** under "Build configuration", one bullet for `Directory.Build.targets`; under "Commands", how to run the Pester tests; a pointer to the new CONTRIBUTING section. Set the spec's status line to approved, implemented by this plan.

- [ ] **Step 3: The orchestrator runs every suite**, Golden in the background, and opens the pull request. Expected totals: Architecture grows by the tests added in Tasks 1 and 4; the other five suites unchanged from `1.0.0` (Cli 668, Runtime 257, NUnit 2, XUnit 1, Golden 72).

- [ ] **Step 4: After the maintainer merges, run the audit once for real:** `gh workflow run audit.yml`. Expected: the run succeeds, and no issue is created, because both refs are clean. If it creates one, read it before doing anything else.

---

## Phase 2 — the scheduled routine (second pull request)

### Task 7: Decide what is due

**Files:**
- Modify: `scripts/maintenance/Maintenance.psm1`
- Create: `scripts/maintenance/what-is-due.ps1`
- Test: `scripts/maintenance/tests/WhatIsDue.Tests.ps1`

**Interfaces:**
- Consumes: `Read-AuditIssueMarker`, `holds.json`.
- Produces:
  - `Get-MaintenanceDue -Now <datetime> -WeeklyPrCreatedAt <datetime[]> -OutdatedInPolicy <int> -AuditEntries <AuditEntry[]> -SecurityPrBodies <string[]> -LatestReleaseTag <string?> -ReleaseInstallable <bool> -ExamplesVersion <string> -PostReleasePrOpen <bool> -FailingMaintenancePrs <int[]> -LastAuditRunAt <datetime?>` → `@{ Modes = <string[]>; AuditStale = <bool>; Reasons = <string[]> }`.
  - `what-is-due.ps1 [-Repo <owner/name>]` → that object as JSON on stdout. It changes nothing.

Rules, exactly:
- `weekly` is due when no PR labelled `maintenance:weekly`, in any state, was created at or after the most recent Monday 12:00 UTC, **and** either `OutdatedInPolicy` is above zero or an audit entry is `fixture` and `OnMain`.
- `security` is due when an audit entry is `shipped` and `OnMain` and no PR labelled `maintenance:security`, in any state, has `<!-- finding:<Key> -->` in its body. A closed, unmerged PR counts: the maintainer declined it, and `[no-fix-in-policy]` says the run does not ask twice.
- `post-release` is due when `LatestReleaseTag` is set, differs from `ExamplesVersion`, `ReleaseInstallable` is true, and no such PR is open.
- `repair` is due when `FailingMaintenancePrs` is non-empty: open PRs labelled `maintenance:*` with a failing check and without `maintenance:repair-attempted`.
- `Modes` is ordered `security`, `repair`, `post-release`, `weekly`. The caller takes the first (`[one-mode-per-run]`).
- `AuditStale` is true when `LastAuditRunAt` is null or more than 3 days before `Now`.

- [ ] **Step 1: Write the failing tests,** one per rule and its negation, with `-Now ([datetime]'2027-01-06T09:00:00Z')` (a Wednesday; the week began Monday 2027-01-04 12:00 UTC):

```powershell
It 'is not due weekly when a weekly PR was opened this week'      { -WeeklyPrCreatedAt 2027-01-05 → Modes -NotContains 'weekly' }
It 'is due weekly when the last weekly PR predates this Monday'   { -WeeklyPrCreatedAt 2026-12-29, -OutdatedInPolicy 3 → Contains 'weekly' }
It 'is not due weekly when nothing is outdated and nothing is open' { -OutdatedInPolicy 0, no entries → Modes is empty }
It 'is due weekly for a fixture finding with nothing outdated'    { … }
It 'is due for a shipped finding with no PR'                      { → Modes[0] is 'security' }
It 'is not due for a shipped finding whose PR was declined'       { body contains the finding marker → NotContains 'security' }
It 'ignores a finding that is only on the tag'                    { OnMain $false → NotContains 'security' }
It 'is due post-release only when the tag is installable'         { … }
It 'puts security before weekly'                                  { both due → Modes is @('security','weekly') }
It 'reports a stale audit after three days'                       { LastAuditRunAt 2027-01-02 → AuditStale $true }
It 'reports a stale audit when it has never run'                  { $null → $true }
```

- [ ] **Step 2: Run and confirm failure.**
- [ ] **Step 3: Implement `Get-MaintenanceDue`.**
- [ ] **Step 4: Run the tests.** Expected: PASS.
- [ ] **Step 5: Implement `what-is-due.ps1`.** Inputs: PRs and their labels, bodies and check states from `gh pr list --state all --label … --json`; the audit issue's body via its label; `OutdatedInPolicy` from `dotnet list InTest.sln package --outdated --highest-minor --format json`, minus anything matched by `holds.json`, restored into an isolated cache; the latest tag from `gh api …/releases/latest`; `ReleaseInstallable` from whether `https://api.nuget.org/v3/registration5-gz-semver2/intest.cli/<tag>.json` answers 200; `ExamplesVersion` from the `intestVersion` shared by the six `examples/*/intest.json` files (throw if they disagree); `LastAuditRunAt` from `gh run list --workflow audit.yml --status completed --limit 1`.
- [ ] **Step 6: Run it against the live repository** and paste the JSON into the PR description. Check each field against what `gh` shows by hand.
- [ ] **Step 7: Commit.**

### Task 8: The agents, the procedures, the workflow and the command

**Files:**
- Create: `.claude/agents/intest-maintainer.md`, `.claude/agents/intest-maintenance-reviewer.md`
- Create: `.claude/skills/intest-maintenance/SKILL.md`, and `procedures/weekly.md`, `security.md`, `post-release.md`, `repair.md` beside it
- Create: `.claude/workflows/intest-maintenance-run.js`
- Modify: `.gitignore`
- Test: `tests/InTest.Architecture.Tests/MaintenanceRoutineFilesTests.cs`

**Interfaces:**
- Consumes: `what-is-due.ps1`; the labels and finding marker from `[labels-are-state]`.
- Produces: the slash command `/intest-maintenance [--dry-run] [--mode <security|repair|post-release|weekly>]`; the workflow `intest-maintenance-run`, taking `{ mode, worktree, branch, findingKeys }` and returning `{ mode, branch, verdict: 'pass' | 'fail', findings: [{ file, problem, evidence }], summary }`.

- [ ] **Step 1: Write the failing tests** in `MaintenanceRoutineFilesTests.cs`:

```csharp
[TestMethod] public void BothAgentsArePinnedToSonnet()          // frontmatter has "model: sonnet"
[TestMethod] public void TheReviewerHasNoEditOrWriteTool()      // its "tools:" line names neither Edit nor Write
[TestMethod] public void EveryModeTheCommandAcceptsHasAProcedure() // the four procedure files exist
[TestMethod] public void WorktreesAndLocalSettingsStayUntracked()  // .gitignore lists .claude/worktrees/ and .claude/settings.local.json
```

- [ ] **Step 2: Run and confirm failure.**

- [ ] **Step 3: Write `intest-maintainer.md`.** Frontmatter: `name: intest-maintainer`, a one-line description, `model: sonnet`, `tools: Read, Edit, Write, Grep, Glob, Bash, PowerShell`. The body is the standing rules, each one sentence, taken from Global Constraints plus these: work only inside the worktree path you are given; never touch `.github/`; never edit a test, a guard or `holds.json` to obtain green; a package matched by `holds.json` is not updated and is listed instead; when a transitive package must be pinned add both the `PackageVersion` and the `PackageReference` with a comment naming the advisory and the parent; remove a transitive pin whose parent now resolves a fixed version (check with `dotnet nuget why`); sync `InitCommand.cs` and `CompileVerificationTests.cs` whenever a coupled version moves; if a committed `samples/*.json` changes, revert the bump that caused it and say so; add a changelog entry when a shipped package's dependency floor moves; commit but never push, open a PR or merge; report what you ran with real output, and what you did not run.

- [ ] **Step 4: Write `intest-maintenance-reviewer.md`.** Frontmatter: `name: intest-maintenance-reviewer`, `model: sonnet`, `tools: Read, Grep, Glob, Bash`. Body: you are given a worktree and a mode and nothing about what the implementer says it did; read the diff against `origin/main` and the repository; answer the mode's checklist; return `verdict` and `findings`. The checklists: every mode — no file under `.github/` changed, no test or guard weakened, `holds.json` unchanged and nothing it matches updated, a forced restore into an isolated cache succeeds, no vulnerable or deprecated package remains in a packable project, `PackageVersionCouplingTests` passes. Weekly — no major taken; every new transitive pin has both halves and a comment; committed sample specs unchanged. Security — the named finding is gone from `dotnet list package --vulnerable`; an out-of-policy fix or a suppression is the only change in its PR and says which rule it breaks. Post-release — `scripts/ci/examples.ps1` passes against the published packages; `PackageValidationBaselineVersion` equals the released tag.

- [ ] **Step 5: Write the four procedures.** Each is the ordered steps for its mode and nothing else: `weekly.md` is the seven steps of the spec's `[weekly-update-pr]`, ending with what the PR body must list (majors available and not taken, packages held by `holds.json`, and any Dependabot GitHub Actions PRs waiting for the maintainer); `security.md` is the fix for the named finding keys, with the two branches of `[no-fix-in-policy]`; `post-release.md` is `[post-release-pr]`, following the upgrade instructions in the released version's own changelog section and reporting anywhere they did not hold; `repair.md` is one attempt at a failing check on an existing PR, ending in a diagnosis either way.

- [ ] **Step 6: Write the workflow.** Load the `workflow-authoring` skill first and follow its script API; if that skill cannot be loaded, stop and report so the orchestrator writes this file. Phases, in order: **Implement** (the maintainer agent, given the procedure file and the worktree) → **Review** (the reviewer agent, given the worktree and the mode only) → **Repair** (the maintainer agent, given the reviewer's findings; skipped on `pass`) → **Re-review** (skipped when Repair was skipped). At most one Repair. The agents run strictly one after another.

- [ ] **Step 7: Write `SKILL.md`**, the entry point. Its steps, in this order:
  1. `git fetch origin`. Run `what-is-due.ps1`. With `--dry-run`, print the result and stop.
  2. If `AuditStale`, make sure one open issue labelled `maintenance:audit-stale` exists.
  3. Take the first mode (or `--mode`). None → say "nothing due" and stop, having started no agent.
  4. Per `[own-worktree]`: `git worktree add .claude/worktrees/maintenance-<mode>-<yyyyMMdd> -b maintenance/<mode>-<yyyy-MM-dd> origin/main`. For `repair`, add the worktree on the failing PR's branch instead.
  5. Launch the `intest-maintenance-run` workflow with the mode, worktree, branch and finding keys. This file is what authorises launching it. If a workflow cannot be launched, run the same four phases in sequence with the two agents, and say in the PR body that the fallback was used.
  6. Push the branch and open the pull request from the repository's template, labelled `maintenance:<mode>`, with a `<!-- finding:<Key> -->` line for each finding it addresses. `verdict: pass` → an ordinary PR. `verdict: fail` → a **draft** PR whose body leads with the reviewer's findings. A PR carrying an out-of-policy fix or a suppression also gets `maintenance:out-of-policy` and is always separate from the weekly PR. For `repair`, push to the existing PR, add `maintenance:repair-attempted`, and comment the diagnosis.
  7. `git worktree remove` the worktree. Never merge. Never change the checkout the command was started from.

- [ ] **Step 8: Add `.claude/worktrees/` and `.claude/settings.local.json` to `.gitignore`.** Run `git status --porcelain`; expected: only the files this task created or modified.

- [ ] **Step 9: Run the tests.** Expected: PASS.

- [ ] **Step 10: Commit.**

### Task 9: Prove it, attended and then unattended

This task is run by the orchestrator with the maintainer present, not by a subagent: it uses the app's scheduler and the maintainer's own settings.

- [ ] **Step 1: Dry run.** `/intest-maintenance --dry-run`. Expected: the `what-is-due` JSON and no agent started.

- [x] **Step 2: A real attended run.** Put an uncommitted scratch file in the main checkout first. Run `/intest-maintenance --mode weekly` (Dependabot's open servicing PR means there is something to take). Expected: a PR labelled `maintenance:weekly` from a `maintenance/weekly-…` branch; the reviewer's verdict in its body; the scratch file and the main checkout untouched (Review Focus 5); the worktree removed. Read the PR as a maintainer would. This first PR is the routine's acceptance test.
  Measured 2027-01-01, two runs: the first had every edit refused under `.claude/worktrees/` (issue 68); the second opened pull request 69 after one repair, and its clean-up refused on rewritten line endings, and the worktree was removed by hand after restoring them. The untracked scratch file in the maintainer's checkout was untouched in both runs (`git status --porcelain --branch` there after each: same branch, only that file untracked).

- [x] **Step 3: Schedule it.** Create a daily scheduled task on this machine that runs `/intest-maintenance` in `D:\TestGen`. Trigger it once by hand from the scheduler and do not touch the machine while it runs.
  Measured 2027-01-01: a daily task named `intest-maintenance` was created in the Claude desktop app and started once from the scheduler with nothing typed; it loaded the command through the Skill tool, found nothing due, started no agent and removed its worktree in under two minutes. Whether the machine went untouched is not established: nothing was typed into the run, but the maintainer was at the machine. The app stored no permission mode with the task, so its runs start in the default mode of the maintainer's Claude Code settings.

- [ ] **Step 4: Record what the unattended run did.** Did the workflow launch, or did the run stop at a permission prompt? If it stopped: list exactly which tool calls prompted, and ask the maintainer before adding any allow rule to a tracked `.claude/settings.json`. Each rule is theirs to approve, and none may be broader than the routine uses. If a saved workflow cannot launch unattended at all, make the fallback in `SKILL.md` the default and say so there.
  Measured 2027-01-01: the run's transcript shows no refused call and no stop for an approval (the maintainer was at the machine, so a prompt answered by hand is not excluded) and the run added no allow rule, but nothing was due, so whether the workflow launches with nobody present is still open.

- [ ] **Step 5: Write the result** — launched or fallback, the rules approved, the date — into `SKILL.md` and into the CONTRIBUTING section in Task 10, as a measured fact.

### Task 10: Write Phase 2 down, and open its pull request

**Files:**
- Modify: `CONTRIBUTING.md`, `CLAUDE.md`

- [ ] **Step 1: Extend the "Maintenance" section:** what the scheduled run does and that it never merges; the four modes and their order; the labels and what each means; how to run it by hand and how to dry-run it; how to stop it; that a declined security PR is not reopened; what the maintainer does each week (approve the weekly PR, approve Dependabot's action PRs) and on a release; and that the maintainer adds themselves as a required reviewer on the `nuget-release` environment, which only the owner can do.
- [ ] **Step 2: Add a pointer in `CLAUDE.md`** to the command and to the section.
- [ ] **Step 3: The orchestrator runs every suite and opens the pull request.** Expected: Architecture grows by Task 8's four tests; the other five unchanged.

## Only the maintainer can do these

- Approve and merge both pull requests, and every PR the routine opens afterwards.
- Add a required reviewer to the `nuget-release` environment.
- Approve any allow rule Task 9 turns out to need.
- Install Pester 5 on this machine, if Task 2 finds it missing.
