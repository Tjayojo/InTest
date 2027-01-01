# Weekly update

One consolidated change on the branch the worktree is on. The entry point opens the pull request.
Never edit `.github/`, never edit `examples/` (they stay on the published release), and never put an
out-of-policy fix or a suppression in this branch.

1. Take every patch and minor update available within CONTRIBUTING.md's "Dependency policy". Inputs:
   the open Dependabot pull requests (`gh pr list --author "app/dependabot" --state open --json
   number,title,headRefName`) and, after `dotnet restore InTest.sln -p:NuGetAudit=false`,
   `dotnet list InTest.sln package --outdated --highest-minor --no-restore`
   (`scripts/ci/dependency-audit.ps1`'s header says why both flags).
   Majors are not taken: note them from `dotnet list InTest.sln package --outdated --no-restore`.
   Check `scripts/maintenance/holds.json` before taking each one.
2. Apply the updates in `Directory.Packages.props` and sync the coupled sites.
3. Fix advisories that have a fix within policy, including fixture ones. Where a transitive package
   must be pinned, add both halves with the comment. Remove each existing transitive pin that is no
   longer needed, checked as your standing rule on removing a pin says
   (`.claude/agents/intest-maintainer.md`).
4. Verify, with `-p:NuGetAudit=false` on restore, build and test: `dotnet restore InTest.sln
   --force`; `dotnet build InTest.sln` with no warnings; `dotnet list InTest.sln package
   --vulnerable --include-transitive --no-restore` and `--deprecated --no-restore` show nothing that
   has a fix within policy (a stable patch or minor that resolves it, not held by `holds.json`), and
   nothing your change introduced; the five fast suites pass (all but `InTest.Golden.Tests`, per CLAUDE.md's
   "Commands"). What you cannot make pass, report; do not work around it.
5. After the build, check that no committed `samples/*.json` changed in content (a line-ending rewrite
   is not one; your standing rules say how to tell). Revert a bump that changes one and say so.
6. Add a `CHANGELOG.md` entry under `Unreleased` when a shipped package's dependency floor moves.
7. Commit (`chore: weekly dependency updates`), then report. The report becomes the pull request
   body, so besides what changed, what you ran and what you did not (the Golden suite is left to CI),
   it must list:
   - majors available and not taken;
   - packages held back by `holds.json`;
   - any open Dependabot GitHub Actions pull requests (branches starting
     `dependabot/github_actions/`) waiting for the maintainer.
