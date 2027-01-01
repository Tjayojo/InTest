# InTest maintenance routine — design

**Status:** approved; implemented by `docs/superpowers/plans/2026-12-31-maintenance-routine.md`.
Phase 1 (detection and reporting) and Phase 2 (the scheduled routine) are implemented. Still
unproven: a scheduled run with work to do and nobody present (the workflow launch, the agents, the
push and the pull request) (`CONTRIBUTING.md`'s "Maintenance" holds the current state).

## Intent

Keep InTest's dependencies current and get a vulnerability fixed quickly, as a standing routine
that does not depend on someone happening to notice. The `1.0.0` release prep is the case this
exists to prevent: it began with six stale update PRs and a `main` that could not restore.

## What actually happened (measured, not recalled)

| Date | Event |
|---|---|
| 2026-11-07 | Last green `Build and test` on `main`. Nothing ran on `main` again until 2026-12-31. |
| 2026-12-02 | GHSA-r5w3-c3gf-w53h published (`YamlDotNet`, reaching `samples/Inventory.Api`). |
| 2026-12-10 | GHSA-jhxf-6qff-p2jg published (`Microsoft.Bcl.Cryptography`, reaching `samples/Orders.Api` and `samples/Identity.Server`). |
| 2026-12-14 | Dependabot PRs #57 and #58 fail `Build the sample APIs` with `NU1903` as an error. |
| 2026-12-22 | Dependabot opens security PR #59. It fails with `NU1010`: it adds a `YamlDotNet` `PackageReference` with no matching `PackageVersion`. |
| 2026-12-31 | Found by hand during release prep. Six Dependabot PRs open, five red. |

So `main` could not complete a forced restore for about four weeks. The signal did exist — three
Dependabot alerts and a security PR — but it arrived as one more red PR in a queue of red PRs, and
the fix it proposed did not work. Four separate weaknesses, each seen directly:

1. **Nothing checks `main` on a schedule.** All three workflows trigger on push, pull request or
   tag only. A fact that changes outside the repository (an advisory) is noticed only when someone
   next pushes.
2. **An advisory anywhere blocks everything.** `TreatWarningsAsErrors` makes NuGet's audit an error
   in every project, so two advisories reaching only sample APIs stopped the whole solution
   restoring, failed `submit-nuget`, and turned unrelated PRs red.
3. **Dependabot's PRs mostly arrive unmergeable**, for three different reasons: test-framework
   bumps trip `PackageVersionCouplingTests` by design (the same versions live in `InitCommand.cs`
   and `CompileVerificationTests.cs`); its security fix was malformed under central package
   management; and it proposes `11.x` for packages that must stay on the `10.0` servicing line.
4. **A fix in a shipped dependency needs a release**, a release is a hand-pushed tag, and the
   `1.0.0` publish ran with no required reviewer on the `nuget-release` environment.

## Goals

- **G1.** A new advisory or deprecation affecting anything this repository restores is reported
  within 24 hours, classified as reaching a shipped artifact or not.
- **G2.** An advisory that reaches only non-shipped projects never blocks unrelated work.
- **G3.** Each week's dependency updates arrive as one PR that is green, or that states exactly why
  it is not.
- **G4.** A vulnerability in a shipped dependency reaches a published release within a stated time.
- **G5.** Everything deliberately held back is looked at on a calendar, not when it breaks.

## Non-goals

- Automatic merging or automatic publishing, in any form.
- Replacing Dependabot.
- Applying major-version upgrades automatically. They are surfaced, not taken.
- Advisories in the .NET runtime itself as they affect adopters' own projects.
- A scheduled full build of `main` as a canary for runner-image or SDK drift. Worth having, but it
  would not have caught this incident sooner than G1 does; left out until it is needed.

## Anti-goals — outcomes that make this a failure even if it "works"

- Automation that can merge to `main` or publish to nuget.org.
- A routine that gets a PR green by weakening a guard (`PackageVersionCouplingTests`, the Golden
  suite, package validation) instead of satisfying it.
- An advisory that is silenced rather than reported.
- Enough noise that the maintainer learns to ignore the routine's output.

## Constraints

- `main` requires one approving review. The automation's GitHub account has push access and no
  admin rights, and cannot approve its own PRs. This is kept, deliberately.
- A nuget.org version is permanent.
- The dependency policy in `CONTRIBUTING.md` applies to every update: stable releases only,
  permissive licences, no deprecated or vulnerable version, actions pinned by commit SHA.
- Third-party versions are duplicated across `Directory.Packages.props`, `InitCommand.cs` and
  `CompileVerificationTests.cs` by an existing decision. This design does not reopen it.
- GitHub disables scheduled workflows in a public repository after 60 days without repository
  activity. The weekly PR normally keeps the repository active; the routine must not silently die
  if it does not.

## Approaches considered

**A. GitHub Actions only.** A scheduled audit workflow, a tighter Dependabot config, and a script
that rewrites the coupled version strings. Deterministic, free and fully auditable. It handles the
failures already seen and nothing new: #59's malformed pin and #56's `NU1608` each needed someone
to read an error and reason about the dependency graph.

**B. Actions detect, a scheduled Claude run repairs. (Chosen.)** Detection stays deterministic and
cheap in Actions. Repair, where judgement is needed, is a scheduled agent that always ends at a
pull request. This matches what the maintainer already does by hand — `git log` shows consolidated
weekly PRs (#36, #51, and #60 in this release) — so it automates an existing routine rather than
inventing one.

**C. Replace Dependabot with Renovate.** Renovate's custom managers could update the coupled
strings in the same PR, removing the largest class of red PRs without an agent. Rejected for now:
it installs a new third-party app with write access, which the dependency policy treats as a
dependency in its own right, and it discards a Dependabot config whose every grouping was
individually verified. Worth revisiting if B proves unreliable.

The maintainer chose how far automation may go: **it stops at a ready PR**. The maintainer
approves, merges, and tags every release.

## Design

### `[daily-audit]` — know within a day

A new scheduled workflow runs once a day and on demand, against **two refs**: `main`, and the
latest release tag. The tag is what nuget.org is actually serving, and a finding there does not
disappear because `main` has already moved past it. At each ref it does a forced restore of the
solution and of every project under `examples/` (which `InTest.sln` does not include), then lists
vulnerable packages (transitive included) and deprecated packages. Each finding is classified:

- **shipped** — it reaches one of the five packed projects under `src/`, or it is a version that
  `intest init` scaffolds into an adopter's project (`[scaffold-pins-are-shipped]` below);
- **fixture** — it reaches only `samples/`, `tests/` or `examples/`.

Findings go into **one rolling GitHub issue**, created when the first finding appears, updated
while any remain, and closed by the workflow only when **both refs** are clean. A shipped finding
fixed on `main` but still present at the latest tag stays listed as "fixed on main, not yet
released", with the advisory's publication date and the date the response time below runs out, so
the release clock is tracked by the issue and not by memory. The issue names the package, the
advisory, its severity, the path that drags it in, and the classification. One issue, not one per
advisory, so it cannot become a queue. A fixture finding that is present only at the tag is not
listed: it needs no release, so there is nothing to do about it (`[tag-only-fixture-is-noise]`).

A **deprecated** package is listed in the same issue. One reaching a shipped artifact is handled
as a moderate finding when a supported replacement exists, and is listed only when none does.

Advisories against GitHub Actions are outside this audit: a restore cannot see them. They remain
Dependabot's alerts.

The workflow needs `issues: write` and nothing else beyond read access. It must fail loudly if the
restore itself cannot run for a reason other than an advisory, rather than report "clean".

### `[scaffold-pins-are-shipped]`

The test-framework versions in `InitCommand.cs` are written into every adopter's project. An
advisory against one of those exact versions is a shipped vulnerability even though no InTest
package depends on it. The audit treats them as shipped.

### `[shipped-vs-fixture]` — stop fixtures blocking work

NuGet audit findings remain build errors, at every severity and including transitive packages, in
the five projects under `src/`. In `samples/`, `tests/` and `examples/` they become warnings that
do not fail the build. `[daily-audit]` is what reports them, so nothing is silenced: the finding
moves from "every PR is red" to "one issue says so".

This is a deliberate loosening and is recorded as one. The alternative — keep them as errors
everywhere — is what turned two fixture advisories into a four-week outage of unrelated work.

### `[weekly-update-pr]` — updates arrive mergeable

A scheduled Claude run on the maintainer's own machine, using the `Dexom-GH` GitHub login that
machine already has. That is the arrangement the `1.0.0` release used: the account can push and
open a PR, cannot approve or merge its own, and so every PR it opens is one the owner account can
review. No new credential or repository secret is introduced. The command refuses to run when the
active login is the repository owner. It judges and edits only a fresh worktree of `origin/main`,
while its own files (skill, procedures, agents, workflow, scripts) come from the checkout it runs in.

The run only happens while that machine is on. Detection does not depend on it (`[daily-audit]`
runs in GitHub Actions), and the run is written to catch up: it decides what to do from the state
it finds, not from the day it expected to run on, so a missed day costs a day and nothing else.

It runs daily and does nothing unless one of these is true:

- a week's updates are due: Dependabot's Monday run has happened and no update PR from this
  routine has been opened since, nor a weekly needs-you issue this week;
- the `[daily-audit]` issue is open with a **shipped** finding, on `main` outside `examples/`, that
  no security PR, open or closed, and no open needs-you issue addresses (a deprecation with no
  supported replacement is only listed and does not count);
- a release needs its follow-up (`[post-release-pr]`).

When it acts, it produces **one consolidated PR**, never several:

1. Take every patch and minor update available within policy, using Dependabot's open PRs and the
   outdated-package list as inputs. Majors are excluded and listed in the PR body instead.
2. Apply them in `Directory.Packages.props` and sync the coupled sites.
3. Fix advisories. Where a transitive package must be pinned, add both the `PackageVersion` and
   the `PackageReference`, with a comment naming the advisory and the parent that drags it in.
   Remove any existing transitive pin whose parent now resolves a fixed version on its own.
4. Verify: forced restore, build with no warnings, no vulnerable or deprecated package left that has
   a fix within policy and none newly introduced, the five fast suites. The Golden suite is left to
   CI on the PR.
5. Check that committed fixtures did not drift (`samples/*.json`); revert a bump that changes one's
   content (a line-ending rewrite does not count; `.claude/agents/intest-maintainer.md` says how to
   tell) and say so.
6. Add a changelog entry when a shipped package's dependency floor moves.
7. Open the PR from the repository's template, with what was run and what was not.

If CI on the PR fails, the run makes one repair attempt and otherwise leaves the PR open with a
diagnosis. It never edits a test or a guard to obtain green and never merges.

**It does not touch `.github/` at all.** GitHub Actions bumps stay as Dependabot's own PRs for the
maintainer to approve; they change no coupled site and arrive green (#43, #44 and #45 did). This
keeps the automation's credential unable to edit the workflow that publishes. The weekly PR's body
lists any action PRs that are waiting.

**It does not update `examples/` week to week.** Each example stays pinned to what the latest
published release scaffolds, which is what makes it evidence about the published packages. See
`[post-release-pr]`.

Dependabot's NuGet PRs are left for Dependabot to close once `main` carries their versions.

### `[no-fix-in-policy]` — when the rules have no answer

Sometimes the only fixed version is a major, a prerelease, or breaks a deliberate pin, or no fix
exists yet. Without a rule, a shipped finding would then keep `src/` red indefinitely, which is the
outage this design exists to prevent.

- **A fix exists but is outside policy.** The run opens it as a **separate** PR, labelled as
  out-of-policy and saying exactly which rule it breaks, never folded into the weekly PR. Taking it
  is the maintainer's decision, made by approving or closing that PR.
- **No fix exists.** The run opens a PR adding a suppression for that one advisory, carrying the
  advisory link, the reason, and a date to look again. The audit issue keeps listing it, marked
  suppressed, so nothing is silenced: the build stops failing, the report does not stop.

Because both arrive as PRs, neither happens without the maintainer's approval. The run opens each
once and does not act again on the same finding until something about it changes (as built, the
finding's key is only the advisory and the package, so nothing about it changes that). A run with
nothing to open leaves a `maintenance:needs-you` issue instead, and does not act on that finding
again while the issue is open.

### `[post-release-pr]` — the follow-up every release needs

Every release leaves the same follow-up, done by hand in #63: the six examples move to the new
version, `PackageValidationBaselineVersion` moves, and the prose naming the published version is
updated. When the daily run sees that the latest release tag is installable from nuget.org and
newer than what `examples/` pins, it prepares that PR, following the upgrade instructions in the
release's own changelog and reporting anywhere they did not hold.

### `[packaged-as-agents]` — how the scheduled run is put together

The routine is three small pieces, all committed to this repository under `.claude/`, so that what
runs unattended is reviewed and versioned like any other change rather than held in a scheduler's
prompt. (`skills/` at the repository root is for adopters and is not where these go.)

- **An implementer agent**, pinned to Sonnet. It carries the repository's rules so that no run has
  to be told them again: one step per shell call; restores go to an isolated package cache; the
  coupled version sites move together; nothing under `.github/` is touched; a guard is satisfied,
  never weakened; suites that shell out to `dotnet test` run with the agent environment variables
  unset. Each of these had to be restated by hand in every brief during the `1.0.0` release.
- **A reviewer agent**, read-only. It is given the diff and the repository, and deliberately not
  the implementer's account of what it did, and reports whether the change does what the routine
  requires. A reviewer handed a summary checks whether the summary's edits landed; one handed the
  artifact checks whether the change works. Dependabot's malformed #59 is the kind of fix this
  exists to stop before a PR is opened. It also says which findings the change resolved; only those
  are marked as answered.
- **A saved Claude workflow**, `intest-maintenance-run`, that fixes the order: implement, review,
  allow the implementer one repair if the review finds something, review again. The command decides
  what is due before it and opens the PR after it. It is not named after the command because a saved
  workflow is also run as `/<name>`. A single prompt would have to remember to review its own work;
  a workflow cannot skip the step.

**One writer at a time.** Only the implementer changes files, and the reviewer runs after it, never
beside it. Concurrent writers in one checkout have duplicated edits and broken the build here
before.

**The entry point is a slash command**, and the scheduler calls that command. So the routine can be
run by hand after the machine has been off, or dry-run, exactly as the scheduler would run it.

**A quiet day costs almost nothing.** The entry point does the cheap check itself — is a week's
update due, is there a shipped finding with no PR, does a release need its follow-up — and exits
when the answer to all three is no. The workflow and its two agents start only when there is work.

**Unverified, with a fallback.** It has not been confirmed that a scheduled task on this machine
can launch a saved workflow unattended without stopping at a permission prompt. If it cannot, the
entry point runs the same two agents in sequence itself. That keeps the independent review and
loses only the guarantee that the order cannot be skipped. The builder establishes which by a real
unattended run, not by reading documentation.

**Measured 2027-01-01.** A daily scheduled task, started once from the scheduler with nothing typed,
loaded the command through the Skill tool and ran as far as "nothing due", then cleaned up, with no
refused tool call or stop for an approval in its transcript (the maintainer was at the machine, so
that cannot exclude a prompt answered by hand). Nothing was due, so launching the workflow, the
agents' edits, the push and `gh pr create` are still unproven with nobody present, and the fallback
stays a fallback.

The simpler alternative, one command with no separate agents, was rejected because it drops the
independent review.

"Workflow" here means a Claude workflow on the maintainer's machine. The only GitHub Actions
workflow this design adds is `[daily-audit]`.

### `[quiet-dependabot]` — remove the predictable noise

Dependabot is told to ignore major-version updates for the `10.0` servicing-line packages and for
the packages held deliberately, and the two transitive security pins are covered so that a
samples-only pin is not proposed a major bump (#61 is the example). Every ignore carries the reason
and the condition for lifting it, in the existing style of `.github/dependabot.yml`. No ignore may
suppress a security update.

### `[patch-release-rule]` — shipped fixes reach adopters

Two artifacts differ in how a fix reaches adopters, and the rule follows from that:

- **`InTest.Cli` bundles its dependencies.** A vulnerable bundled assembly can only be fixed by
  publishing a new CLI.
- **The runtime and adapter packages declare dependencies.** An adopter can override a version
  themselves, but the published floor stays vulnerable until a release raises it.

| Finding | Ready PR (automation) | Published release (maintainer) |
|---|---|---|
| High or critical, shipped | within 2 days of the advisory | within 7 days |
| Moderate or low, shipped | next weekly PR | next regular release, at most 30 days |
| Fixture only | next weekly PR | no release needed |

**Which version number.** If `main` since the last tag holds only patch-level changes, tag the next
patch. If it holds anything more, release it as the next minor: the compatibility contract already
lets runtime `N.x` accept code generated by CLI `N.y`, so a minor is safe for adopters and avoids
maintaining a patch branch for the current major.

**Dependency floors.** A shipped package's dependency floor rises only in a minor release, unless
an advisory requires it sooner. Raising a floor forces every adopter pinning the older version to
change their project, as the `1.0.0` examples upgrade showed (`NU1605`, `NU1608`).

**The publish gains a gate.** The maintainer adds themselves as a required reviewer on the
`nuget-release` environment, so a tag push waits for an approval before anything irreversible
happens. This is a repository setting only the owner can change.

### `[held-back-review]` — a calendar for what was skipped

Once a quarter the audit workflow opens a checklist issue covering: majors now available; the SDK
pin in `global.json`; each deliberate pin and whether its lift condition is now met
(`Microsoft.Extensions.ApiDescription.Server` with Swashbuckle, NSwag 14.8 and the generator stamp,
`System.CommandLine` 3.x); transitive security pins still in place; that the `nuget-release`
reviewer is still configured; and the `InTest` ID-prefix reservation.

### `[written-down]`

`CONTRIBUTING.md` gains a "Maintenance" section stating the routine, the response times, and what
the maintainer does when the audit issue opens or the weekly PR arrives. `CLAUDE.md` gains a short
pointer to it. The routine must be followable by someone who never read this document.

## Whose decision each part was

**The maintainer's:** automation stops at a ready PR; the maintainer approves, merges and tags.
The scheduled run executes on the maintainer's machine with the existing `Dexom-GH` login, chosen
over a cloud agent (its GitHub identity was unverified, and an owner-authored PR could not be
approved by the owner) and over GitHub Actions (two long-lived secrets in a repository that has
none). The routine is packaged as custom agents and a saved workflow (`[packaged-as-agents]`),
proposed by the designer in answer to the maintainer's question and accepted.

**The designer's calls, open to correction:** the response times in the table above; one rolling
audit issue rather than one per advisory; a daily agent run that usually does nothing rather than
a weekly one, so a shipped finding is not left until the next update day; releasing as a minor
rather than keeping a patch branch; treating scaffolded versions as shipped; fixture advisories as
warnings; leaving out a scheduled full build; auditing the latest release tag as well as `main`;
keeping the automation out of `.github/` entirely; proposing an out-of-policy fix or a recorded
suppression as its own PR when the rules have no answer; treating a shipped deprecation as
moderate; and having the routine prepare the post-release PR.

## Left to the builder

- The exact mechanism for making audit findings warnings outside `src/`.
- How a finding is traced to `src/` versus fixtures, and how scaffold pins are compared.
- The audit issue's format, label, and how it is found again on the next run.
- How the run is scheduled on the machine, and which permissions the unattended session needs so
  that it neither stops at a prompt nor is granted more than the routine uses.
- The exact file layout under `.claude/`, keeping `.claude/worktrees/` and any local settings
  untracked.
- How the run tells that it already has a PR open for the same purpose.
- Tests for whatever scripts this adds, in the style of `scripts/ci/`.
